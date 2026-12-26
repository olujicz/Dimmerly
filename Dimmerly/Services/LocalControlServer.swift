//
//  LocalControlServer.swift
//  Dimmerly
//
//  Local Control: an opt-in HTTP API on 127.0.0.1 that lets apps the user has approved,
//  such as a window manager's bar, read and set display brightness. Direct download only;
//  the sandboxed App Store edition has no network server entitlement.
//

#if !APPSTORE
    import ColorSync
    import CoreGraphics
    import Foundation
    import Network
    import Observation
    import os

    // MARK: - Requests

    /// One parsed HTTP/1.1 request. Header names are lowercased.
    struct LocalControlRequest: Equatable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    enum LocalControlParseResult: Equatable {
        /// More bytes are needed before the request is whole.
        case incomplete
        /// Not a request this server accepts; the connection is closed with 400.
        case invalid
        case complete(LocalControlRequest)
    }

    /// A deliberately small HTTP/1.1 reader: one request per connection, a bounded head, an
    /// optional `Content-Length` body and no chunked encoding. Clients are local apps sending
    /// short JSON, so anything else is refused rather than half-supported.
    enum LocalControlHTTP {
        static let maximumHeadBytes = 8 * 1024
        static let maximumBodyBytes = 4 * 1024

        static func parse(_ data: Data) -> LocalControlParseResult {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                // The head may be exactly `maximumHeadBytes` long with part of the terminator still to come.
                return data.count > maximumHeadBytes + 3 ? .invalid : .incomplete
            }
            guard data.distance(from: data.startIndex, to: end.lowerBound) <= maximumHeadBytes,
                  let head = String(data: data[data.startIndex ..< end.lowerBound], encoding: .utf8)
            else { return .invalid }
            var lines = head.components(separatedBy: "\r\n")
            let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
            guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1."), !requestLine[0].isEmpty
            else { return .invalid }
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { return .invalid }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                // A repeated header (two Hosts, say) is refused, so the checks below see the only value.
                guard !name.isEmpty, headers[name] == nil else { return .invalid }
                headers[name] = value
            }
            guard headers["transfer-encoding"] == nil else { return .invalid }
            var length = 0
            if let raw = headers["content-length"] {
                guard let value = Int(raw), (0 ... maximumBodyBytes).contains(value) else { return .invalid }
                length = value
            }
            let bodyStart = end.upperBound
            guard data.distance(from: bodyStart, to: data.endIndex) >= length else { return .incomplete }
            let body = Data(data[bodyStart ..< data.index(bodyStart, offsetBy: length)])
            return .complete(LocalControlRequest(
                method: String(requestLine[0]),
                path: String(requestLine[1]),
                headers: headers,
                body: body
            ))
        }
    }

    // MARK: - Responses

    struct LocalControlResponse: Equatable {
        let status: Int
        let body: Data
        var headers: [String: String] = [:]

        private struct Failure: Encodable {
            let error: String
            var retryAfter: Int?
        }

        static func json(_ status: Int, _ value: some Encodable) -> Self {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return Self(status: status, body: (try? encoder.encode(value)) ?? Data("{}".utf8))
        }

        static func error(_ status: Int, _ code: String) -> Self {
            json(status, Failure(error: code))
        }

        /// A refusal that is worth trying again after `seconds`.
        static func error(_ status: Int, _ code: String, retryAfter seconds: Int) -> Self {
            var response = json(status, Failure(error: code, retryAfter: seconds))
            response.headers["Retry-After"] = String(seconds)
            return response
        }

        static var unauthorized: Self {
            var response = error(401, "unauthorized")
            response.headers["WWW-Authenticate"] = "Bearer"
            return response
        }

        var serialized: Data {
            let head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
                + "Content-Type: application/json\r\n"
                + "Content-Length: \(body.count)\r\n"
                + "Cache-Control: no-store\r\n"
                + headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
                + "Connection: close\r\n\r\n"
            return Data(head.utf8) + body
        }

        private static func reason(_ status: Int) -> String {
            switch status {
            case 200: "OK"
            case 201: "Created"
            case 400: "Bad Request"
            case 401: "Unauthorized"
            case 403: "Forbidden"
            case 404: "Not Found"
            case 405: "Method Not Allowed"
            case 409: "Conflict"
            case 429: "Too Many Requests"
            case 503: "Service Unavailable"
            default: "Error"
            }
        }
    }

    // MARK: - Routes

    /// A display as Local Control reports it. `uuid` is the Core Graphics display UUID, the
    /// identifier other macOS tools (window managers, `m1ddc`) also use.
    struct LocalControlDisplay: Codable, Equatable {
        let uuid: String
        let name: String
        /// Percent. Dimmerly never sets a display below 10 %, but a value read back from the
        /// monitor's hardware can be lower, so a GET can report less than 10.
        let brightness: Int
        let builtIn: Bool
    }

    @MainActor
    protocol LocalControlDisplays: AnyObject {
        var localControlDisplays: [LocalControlDisplay] { get }
        /// Sets a display's brightness from a percentage and returns the display as it is now,
        /// or nil when no connected display has that UUID.
        func setLocalControlBrightness(_ percent: Double, forUUID uuid: String) -> LocalControlDisplay?
    }

    /// The API, version 1. This is the contract clients are written and tested against.
    ///
    /// ## Who can connect
    ///
    /// Only programs of the user running Dimmerly. A connection from another user account is
    /// closed without an answer before anything is read from it, so it can't ask for approval,
    /// use up the one waiting request or cause a pause. `LocalControlLookup` finds the
    /// process by the connection's addresses and ports; when it finds none, or the process ends or
    /// changes its program before the request is answered, the connection is closed as well. A
    /// proxy the user runs counts as the user.
    ///
    /// Capacity is shared out so that a burst of connections can't lock approved apps out: at most
    /// 32 connections wait for their lookup, at most 16 are verified, programs with no approval hold
    /// at most 8 of those, and one program holds at most 8. A connection over a limit is closed
    /// unread, so the app retries. A flood from another account still keeps the waiting places busy
    /// while it lasts, but never holds them for more than a lookup, and can't hold a verified one.
    ///
    /// ## Getting access
    ///
    /// An app asks once, when the user chooses to connect it, and keeps the key it is given. The
    /// program that asks has to collect the key and use it itself: a helper with an identifier of
    /// its own can't do one of these for a signed app. See "What a copied key can do".
    ///
    /// `POST /v1/pairings` with `{"name": "Mullion"}` asks the user for approval:
    ///
    /// - `201 {"expiresIn":120,"id":"<64 hex digits>","status":"pending"}`: Dimmerly is asking. Keep
    ///   `id` secret: it is what the key is collected with. The name is shown as the app's own claim,
    ///   without control and bidirectional characters and cut to 40 characters, next to the program
    ///   that holds the connection.
    /// - `400 {"error":"invalid_name"}`: no name, or nothing visible in it.
    /// - `409 {"error":"pairing_in_progress","retryAfter":90}`: another request is waiting. There
    ///   is never more than one.
    /// - `429 {"error":"pairing_paused","retryAfter":60}`: the last request was refused or left
    ///   unanswered. The pause starts at a minute and doubles each time in a row, up to an hour. It
    ///   applies to every app, and ends early when the user switches Local Control off and on.
    ///
    /// `retryAfter` is in seconds and is also sent as `Retry-After`.
    ///
    /// `GET /v1/pairings/{id}` says how it went. Ask at most every two seconds:
    ///
    /// - `200 {"expiresIn":118,"status":"pending"}`: not answered yet.
    /// - `200 {"key":"<64 hex digits>","status":"approved"}`: the key. It is the same key if the
    ///   same process asks again within a minute of the first time, for an answer that got lost; no
    ///   other program gets it, and not while another process holds the connection too (`404`), or
    ///   if that can't be found out (`503 program_not_checked`). After that minute the request is
    ///   gone. A key not collected within five minutes of the approval is void.
    /// - `200 {"status":"denied"}` or `200 {"status":"expired"}`: ask again only when the user does.
    /// - `404 {"error":"unknown_pairing"}`: no such request, or it is over: the key was collected a
    ///   minute ago, the
    ///   request is more than five minutes past its end, Local Control was switched off, or the program
    ///   asking isn't the one that made the request.
    ///
    /// ## Using it
    ///
    /// Requests for displays need `Authorization: Bearer <key>`. Without a valid key the answer is
    /// `401 {"error":"unauthorized"}`, which also means that the user removed the app, or that the key
    /// belongs to another program: drop the key and let the user connect again.
    ///
    /// - `GET /v1/displays` → `{"displays":[LocalControlDisplay],"version":1}`
    /// - `PUT /v1/displays/{uuid}` with `{"brightness": 0–100}` → the display after the change.
    ///   A 200 means Dimmerly accepted the value (raised to its 10 % floor) and sent it on; it
    ///   does not mean the monitor confirmed it.
    ///
    /// ## When the program can't be checked
    ///
    /// A request for approval, for its outcome or for displays can get
    /// `503 {"error":"program_not_checked"}`: macOS couldn't check the signature of the program, for
    /// example because it was replaced on disk while it runs. Nothing was done. Keep the key or the
    /// request's `id` and ask again later. It works again only once the check succeeds, which may take
    /// until the app is restarted, or never if its signature is damaged.
    ///
    /// ## What is protected
    ///
    /// Every request, for pairings too, must name this server in `Host` (`127.0.0.1:port` or
    /// `localhost:port`) and carry neither `Origin` nor `Sec-Fetch-Site`. Web pages therefore can't
    /// ask for approval (a POST always carries `Origin`), and have no key. The `Host` check defeats
    /// DNS rebinding.
    ///
    /// Other user accounts are refused before they can send anything, even with a key. Within the
    /// user's own account, an app needs a key, which it gets when the user approves it.
    ///
    /// ## What a copied key can do
    ///
    /// For an app signed by an identified developer that keeps other software out
    /// (`LocalControlSignature` has the rules), a copied key alone doesn't work from another program.
    /// Approval records a requirement for the app's code signature, and every request with the key is
    /// checked against the program that holds its own connection. Another app of the same developer,
    /// or a copy signed by someone else, gets the same 401 as a wrong key, and the approval stays. The
    /// app can be moved, and updated as long as it stays signed by that developer under the same
    /// identifier, with the hardened runtime and without an entitlement that lets other software in.
    /// Only such a program can collect the key, too. The app must open its sockets close-on-exec, as
    /// URLSession and Network.framework do; otherwise a request could come from whoever started it.
    ///
    /// For any other program the key is all there is: one that isn't signed or is signed ad hoc,
    /// Apple's own, such as `curl` and the shells, and one that runs anyone's code or lets it in. Any
    /// program of this user that has the key can use it, and any that has the request's `id` can collect
    /// it. The prompt and Settings say so. An app approved by its signature never falls back to this.
    ///
    /// This is no protection against all other software in the account. Not stopped are:
    ///
    /// - software that changes Dimmerly's saved settings, where the approved apps are listed,
    /// - software that gets the approved app to act for it, for example as an add-on or a script the
    ///   app runs,
    /// - software with administrator rights.
    ///
    /// Software in the account can also set brightness without Dimmerly, for example over DDC.
    ///
    /// Switching Local Control off pauses approved apps; they work again once it is back on.
    /// Removing an app ends its access for good.
    @MainActor
    enum LocalControlRouter {
        static let version = 1

        private struct DisplayList: Encodable {
            let version: Int
            let displays: [LocalControlDisplay]
        }

        private struct BrightnessChange: Decodable {
            let brightness: Double?
        }

        private struct PairingRequest: Decodable {
            let name: String
        }

        private struct Pairing: Encodable {
            let status: String
            var id: String?
            var key: String?
            var expiresIn: Int?
        }

        /// What a request that passed the first checks asks for.
        private enum Route {
            case requestApproval(name: String)
            case outcome(request: String)
            case displays(uuid: String?, app: LocalControlApp)
        }

        private enum Step {
            case answered(LocalControlResponse)
            /// The answer depends on which program asks.
            case needsPeer(Route)
        }

        /// The answer to a request that is refused whichever program sent it, for example for an
        /// unknown key, or nil. Lets the server skip the signature check for those.
        static func refusal(
            of request: LocalControlRequest, port: UInt16, access: LocalControlAccess
        ) -> LocalControlResponse? {
            guard case let .answered(response) = firstStep(request, port: port, access: access) else { return nil }
            return response
        }

        /// Goes through everything again, so what changed during the signature check counts.
        static func respond(
            to request: LocalControlRequest,
            port: UInt16,
            displays: LocalControlDisplays,
            access: LocalControlAccess,
            peer: LocalControlPeer
        ) -> LocalControlResponse {
            switch firstStep(request, port: port, access: access) {
            case let .answered(response):
                response
            case let .needsPeer(.requestApproval(name)):
                answer(to: access.request(name: name, from: peer))
            case let .needsPeer(.outcome(id)):
                outcome(of: access.status(ofRequest: id, from: peer))
            case let .needsPeer(.displays(uuid, app)):
                switch app.protection.verdict(for: peer.signature) {
                case .accepted: display(request, uuid: uuid, displays: displays)
                case .uncertain: notChecked
                case .refused: .unauthorized
                }
            }
        }

        private static func firstStep(
            _ request: LocalControlRequest, port: UInt16, access: LocalControlAccess
        ) -> Step {
            guard request.headers["origin"] == nil, request.headers["sec-fetch-site"] == nil else {
                return .answered(.error(403, "origin_not_allowed"))
            }
            let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
            guard let host = request.headers["host"]?.lowercased(), hosts.contains(host) else {
                return .answered(.error(403, "host_not_allowed"))
            }
            let parts = pathParts(of: request)
            guard parts.count >= 2, parts.count <= 3, parts[0] == "v1" else {
                return .answered(.error(404, "not_found"))
            }
            let item = parts.count == 3 ? String(parts[2]) : nil
            switch parts[1] {
            case "pairings":
                return pairing(request, id: item, access: access)
            case "displays":
                guard let key = bearerKey(request), let app = access.app(forKey: key) else {
                    return .answered(.unauthorized)
                }
                return .needsPeer(.displays(uuid: item, app: app))
            default:
                return .answered(.error(404, "not_found"))
            }
        }

        private static func pathParts(of request: LocalControlRequest) -> [Substring] {
            request.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0].split(separator: "/")
        }

        /// Whether `request` asks for a key that was handed out before.
        static func asksForAKeyAgain(_ request: LocalControlRequest, access: LocalControlAccess) -> Bool {
            let parts = pathParts(of: request)
            guard request.method == "GET", parts.count == 3, parts[0] == "v1", parts[1] == "pairings" else {
                return false
            }
            return access.hasHandedOutKey(ofRequest: String(parts[2]))
        }

        private static var notChecked: LocalControlResponse {
            .error(503, "program_not_checked")
        }

        private static func bearerKey(_ request: LocalControlRequest) -> String? {
            let parts = request.headers["authorization"]?.split(separator: " ") ?? []
            guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
            return String(parts[1])
        }

        private static func pairing(
            _ request: LocalControlRequest, id: String?, access: LocalControlAccess
        ) -> Step {
            guard request.method == (id == nil ? "POST" : "GET") else {
                return .answered(.error(405, "method_not_allowed"))
            }
            if let id {
                return access.hasRequest(id) ? .needsPeer(.outcome(request: id)) : .answered(outcome(of: nil))
            }
            guard let wanted = try? JSONDecoder().decode(PairingRequest.self, from: request.body),
                  let name = LocalControlAppName.cleaned(wanted.name)
            else { return .answered(.error(400, "invalid_name")) }
            if let refusal = access.refusalOfNewRequests() {
                return .answered(answer(to: refusal))
            }
            return .needsPeer(.requestApproval(name: name))
        }

        private static func answer(to result: LocalControlAccess.RequestResult) -> LocalControlResponse {
            switch result {
            case let .created(id, expiresIn):
                .json(201, Pairing(status: "pending", id: id, expiresIn: expiresIn))
            case let .busy(seconds): .error(409, "pairing_in_progress", retryAfter: seconds)
            case let .paused(seconds): .error(429, "pairing_paused", retryAfter: seconds)
            case .uncertain: notChecked
            }
        }

        private static func outcome(of status: LocalControlAccess.RequestStatus?) -> LocalControlResponse {
            switch status {
            case let .pending(expiresIn): .json(200, Pairing(status: "pending", expiresIn: expiresIn))
            case let .approved(key): .json(200, Pairing(status: "approved", key: key))
            case .denied: .json(200, Pairing(status: "denied"))
            case .expired: .json(200, Pairing(status: "expired"))
            case .uncertain: notChecked
            case nil: .error(404, "unknown_pairing")
            }
        }

        private static func display(
            _ request: LocalControlRequest, uuid: String?, displays: LocalControlDisplays
        ) -> LocalControlResponse {
            guard let uuid else {
                guard request.method == "GET" else { return .error(405, "method_not_allowed") }
                return .json(200, DisplayList(version: version, displays: displays.localControlDisplays))
            }
            guard request.method == "PUT" else { return .error(405, "method_not_allowed") }
            guard let change = try? JSONDecoder().decode(BrightnessChange.self, from: request.body),
                  let brightness = change.brightness, brightness.isFinite, (0 ... 100).contains(brightness)
            else { return .error(400, "invalid_brightness") }
            guard let display = displays.setLocalControlBrightness(brightness, forUUID: uuid) else {
                return .error(404, "unknown_display")
            }
            return .json(200, display)
        }
    }

    extension BrightnessManager: LocalControlDisplays {
        var localControlDisplays: [LocalControlDisplay] {
            displays.compactMap(Self.localControlDisplay)
        }

        func setLocalControlBrightness(_ percent: Double, forUUID uuid: String) -> LocalControlDisplay? {
            setLocalControlBrightness(percent, forUUID: uuid, resolvingUUIDsWith: Self.displayUUID)
        }

        /// `resolveUUID` is injectable so tests can use display IDs that are not attached.
        func setLocalControlBrightness(
            _ percent: Double,
            forUUID uuid: String,
            resolvingUUIDsWith resolveUUID: (CGDirectDisplayID) -> String?
        ) -> LocalControlDisplay? {
            guard let display = displays.first(where: {
                resolveUUID($0.id)?.caseInsensitiveCompare(uuid) == .orderedSame
            }) else { return nil }
            setBrightness(for: display.id, to: percent / 100)
            return displays.first(where: { $0.id == display.id }).flatMap {
                Self.localControlDisplay($0, uuid: resolveUUID($0.id))
            }
        }

        private static func localControlDisplay(_ display: ExternalDisplay) -> LocalControlDisplay? {
            localControlDisplay(display, uuid: displayUUID(for: display.id))
        }

        private static func localControlDisplay(_ display: ExternalDisplay, uuid: String?) -> LocalControlDisplay? {
            guard let uuid else { return nil }
            return LocalControlDisplay(
                uuid: uuid,
                name: display.name,
                brightness: Int((display.brightness * 100).rounded()),
                builtIn: display.isBuiltIn
            )
        }

        static func displayUUID(for displayID: CGDirectDisplayID) -> String? {
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
            return CFUUIDCreateString(nil, uuid) as String?
        }
    }

    // MARK: - Admission

    /// Decides which connections get capacity, before anything is looked up or any task is made
    /// for them. It runs on the network queue under a lock, so a burst of connections is turned
    /// away there, cheaply, and never reaches the main actor.
    ///
    /// A connection is *unverified* until `LocalControlLookup` has found a process of this user
    /// behind it, and *verified* after. The two have limits of their own, so connections that are
    /// still being looked up, or turn out to come from another account, can't take the room that
    /// verified connections need. Of the verified ones, programs with no approval can hold only
    /// part, so those that have one keep room, and each program can hold only so many. That also
    /// bounds how many lookups can be waiting.
    ///
    /// What this doesn't stop: connections from another account fill the unverified places for as
    /// long as that account keeps connecting, because nothing says whose a connection is before its
    /// lookup, which is one search at a time. Each leaves within a lookup, so an app that retries
    /// gets in, but one request may be turned away meanwhile. Programs of this user that have no
    /// approval can't take the room kept for approved ones.
    ///
    /// Slots belong to the listener that accepted them: `retire()` ends a listener's, and a late
    /// callback of an old listener is turned away.
    final class LocalControlAdmission: Sendable {
        private enum Slot {
            case unverified
            case verified(program: String, approved: Bool)

            var isUnverified: Bool {
                if case .unverified = self {
                    return true
                }
                return false
            }

            var program: String? {
                if case let .verified(program, _) = self {
                    return program
                }
                return nil
            }

            var isUnapproved: Bool {
                if case let .verified(_, approved) = self {
                    return !approved
                }
                return false
            }
        }

        private struct State {
            var slots: [ObjectIdentifier: Slot] = [:]
            var generation = 0
        }

        let maximumUnverified: Int
        let maximumVerified: Int
        let maximumUnapproved: Int
        let maximumPerProgram: Int
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(maximumUnverified: Int, maximumVerified: Int, maximumUnapproved: Int, maximumPerProgram: Int) {
            self.maximumUnverified = maximumUnverified
            self.maximumVerified = maximumVerified
            self.maximumUnapproved = maximumUnapproved
            self.maximumPerProgram = maximumPerProgram
        }

        /// Names the listener that is running now. Slots are taken for it with `admit`.
        var generation: Int {
            state.withLock(\.generation)
        }

        /// Takes an unverified slot for a connection of listener `generation`, or of the current
        /// one when nil. True also for a connection that already holds one.
        func admit(_ connection: ObjectIdentifier, generation: Int? = nil) -> Bool {
            state.withLock { state in
                if let generation, generation != state.generation {
                    return false
                }
                if state.slots[connection] != nil {
                    return true
                }
                guard state.slots.values.count(where: \.isUnverified) < maximumUnverified else { return false }
                state.slots[connection] = .unverified
                return true
            }
        }

        /// Turns an unverified slot into one held by `program`, which has an approval or not.
        /// False, and the slot is given up, if the verified connections, those of programs with
        /// no approval, or that program's are at their limit.
        func verify(_ connection: ObjectIdentifier, program: String, approved: Bool) -> Bool {
            state.withLock { state in
                guard case .unverified? = state.slots[connection] else { return false }
                let verified = state.slots.values.compactMap(\.program)
                let fits = verified.count < maximumVerified
                    && verified.count(where: { $0 == program }) < maximumPerProgram
                    && (approved || state.slots.values.count(where: \.isUnapproved) < maximumUnapproved)
                guard fits else {
                    state.slots[connection] = nil
                    return false
                }
                state.slots[connection] = .verified(program: program, approved: approved)
                return true
            }
        }

        /// Gives the connection's slot back. Does nothing for one that has none.
        func release(_ connection: ObjectIdentifier) {
            state.withLock { $0.slots[connection] = nil }
        }

        func releaseAll() {
            state.withLock { $0.slots.removeAll() }
        }

        /// Ends the running listener's slots and every later claim to them.
        func retire() {
            state.withLock { state in
                state.slots.removeAll()
                state.generation += 1
            }
        }

        var counts: (unverified: Int, verified: Int) {
            state.withLock { state in
                let verified = state.slots.values.compactMap(\.program).count
                return (state.slots.count - verified, verified)
            }
        }
    }

    // MARK: - Server

    /// Listens on 127.0.0.1 while `AppSettings.localControlEnabled` is on. Off by default.
    @MainActor
    @Observable
    final class LocalControlServer {
        static let shared = LocalControlServer(
            access: LocalControlAccess(defaults: .standard, prompt: LocalControlPrompt())
        )
        nonisolated static let defaultPort: UInt16 = 47321

        enum State: Equatable {
            case stopped
            case starting
            case listening(port: UInt16)
            /// The listener could not be opened or stopped working.
            case failed(Failure)
        }

        enum Failure: Equatable {
            /// Another app already holds the port.
            case portInUse
            case other
        }

        private(set) var state = State.stopped

        private static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "LocalControl")
        /// A connection that has not sent a whole request by then is closed.
        nonisolated static let defaultRequestTimeout: TimeInterval = 5
        /// Connections that hold a verified slot, and the most one program may hold.
        nonisolated static let maximumConnections = 16
        /// Of the verified ones, the most that programs with no approval hold together, which
        /// keeps the rest for approved apps.
        nonisolated static let maximumUnapprovedConnections = 8
        /// More than the six connections a client such as OmniWM opens at once.
        nonisolated static let maximumConnectionsPerProgram = 8
        /// Connections that are still being looked up. Each one costs a search through the user's
        /// processes, so this also bounds the lookups waiting.
        nonisolated static let maximumUnverifiedConnections = 32

        /// An accepted connection, owned by the listener that accepted it.
        private struct Entry {
            let connection: NWConnection
            let listener: ObjectIdentifier
            let port: UInt16
            let timeout: DispatchWorkItem
            /// After this the request is refused even if the connection's cleanup has not run yet.
            let deadline: ContinuousClock.Instant
            let address: LocalControlConnectionAddress?
            /// The process at the other end, once found. Nothing is read or answered before.
            var process: LocalControlProcess?
        }

        /// The approved apps, and the request for approval that may be waiting.
        @ObservationIgnored let access: LocalControlAccess
        @ObservationIgnored private let displays: LocalControlDisplays
        @ObservationIgnored private let port: UInt16
        @ObservationIgnored private let requestTimeout: TimeInterval
        @ObservationIgnored private let queue = DispatchQueue(label: "rs.in.olujic.dimmerly.local-control")
        /// Finding and checking a connection's process takes a few milliseconds; not on the main
        /// actor, and not on the queue that runs the timeouts.
        @ObservationIgnored private let lookupQueue = DispatchQueue(label: "rs.in.olujic.dimmerly.local-control.lookup")
        /// For the search for other processes that hold a connection, which only a key that is handed
        /// out a second time needs.
        @ObservationIgnored private let holderQueue = DispatchQueue(
            label: "rs.in.olujic.dimmerly.local-control.holders"
        )
        @ObservationIgnored private let lookup: LocalControlLookup
        @ObservationIgnored private let admission = LocalControlAdmission(
            maximumUnverified: LocalControlServer.maximumUnverifiedConnections,
            maximumVerified: LocalControlServer.maximumConnections,
            maximumUnapproved: LocalControlServer.maximumUnapprovedConnections,
            maximumPerProgram: LocalControlServer.maximumConnectionsPerProgram
        )
        @ObservationIgnored private var listener: NWListener?
        /// The listener `stop()` cancelled, until it says it is gone. Its port is still taken
        /// until then, so a new listener waits for that.
        @ObservationIgnored private var closingListener: NWListener?
        @ObservationIgnored private var startsOnceClosed = false
        @ObservationIgnored private(set) var isShutDown = false
        /// Every connection that holds a slot. A connection leaves this table exactly once, which
        /// is also what releases its slot, and `stop()` empties it.
        @ObservationIgnored private var connections: [ObjectIdentifier: Entry] = [:]

        /// Connections currently holding a slot.
        var openConnectionCount: Int {
            connections.count
        }

        /// The slots held, for tests.
        var slotCountsForTesting: (unverified: Int, verified: Int) {
            admission.counts
        }

        /// The connections whose process was found, and the running listener, for tests.
        var connectionsForTesting: [NWConnection] {
            connections.values.filter { $0.process != nil }.map(\.connection)
        }

        var listenerForTesting: NWListener? {
            listener
        }

        init(
            access: LocalControlAccess,
            displays: LocalControlDisplays? = nil,
            port: UInt16 = LocalControlServer.defaultPort,
            requestTimeout: TimeInterval = LocalControlServer.defaultRequestTimeout,
            lookup: LocalControlLookup = .system
        ) {
            self.access = access
            self.displays = displays ?? BrightnessManager.shared
            self.port = port
            self.requestTimeout = requestTimeout
            self.lookup = lookup
        }

        /// Starts or stops the server with `settings.localControlEnabled`, now and on every change.
        ///
        /// A change stops the server at once, inside the change itself (`onChange` runs
        /// synchronously, before the new value is stored, on the actor that changes the setting),
        /// so turning the switch off revokes access with no gap and a quick off/on cannot leave
        /// an old connection alive. The deferred call then starts it again if the setting is on.
        func follow(_ settings: AppSettings) {
            if settings.localControlEnabled {
                start()
            } else {
                stop()
            }
            withObservationTracking {
                _ = settings.localControlEnabled
            } onChange: { [weak self] in
                // `AppSettings` is main-actor isolated, so this runs on the main actor.
                MainActor.assumeIsolated {
                    self?.stop()
                    self?.access.allowRequestsAgain()
                }
                Task { @MainActor in self?.follow(settings) }
            }
        }

        func start() {
            guard listener == nil, !isShutDown else { return }
            guard closingListener == nil else {
                startsOnceClosed = true
                state = .starting
                return
            }
            let parameters = NWParameters.tcp
            parameters.acceptLocalOnly = true
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(
                host: .ipv4(.loopback),
                port: NWEndpoint.Port(rawValue: port) ?? .any
            )
            let listener: NWListener
            do {
                listener = try NWListener(using: parameters)
            } catch {
                Self.logger.error(
                    "Local Control could not create its listener: \(error.localizedDescription, privacy: .public)"
                )
                state = .failed(Self.failure(for: error))
                return
            }
            self.listener = listener
            state = .starting
            // Each callback carries the listener it came from, so one that fires late cannot act
            // for a listener started after an off/on.
            listener.stateUpdateHandler = { [weak self] newState in
                Task { @MainActor in self?.listenerChanged(newState, listener) }
            }
            let handler = Self.admittingHandler(admission, generation: admission.generation) { [weak self] in
                self?.accept($0, from: listener)
            }
            listener.newConnectionHandler = handler
            listener.start(queue: queue)
        }

        /// Stops listening, closes every open connection and drops a request for approval with its
        /// prompt, so nothing accepted before this call can still be answered. Approved apps stay.
        func stop() {
            startsOnceClosed = false
            if let listener {
                closingListener = listener
                listener.cancel()
            }
            listener = nil
            admission.retire()
            closeConnections()
            state = .stopped
        }

        /// Stops for good, because Dimmerly is quitting. Quitting can take a while, and nothing may
        /// start Local Control again meanwhile.
        func shutDown() {
            isShutDown = true
            stop()
        }

        /// The listener's handler. Runs on the network queue and, unlike a closure written inside a
        /// main-actor method, isn't isolated to the main actor. It turns a connection away there
        /// when `admission` has no room, so a burst creates no task per connection.
        nonisolated static func admittingHandler(
            _ admission: LocalControlAdmission,
            generation: Int,
            deliver: @escaping @MainActor @Sendable (NWConnection) -> Void
        ) -> @Sendable (NWConnection) -> Void {
            { connection in
                guard admission.admit(ObjectIdentifier(connection), generation: generation) else {
                    connection.cancel()
                    return
                }
                Task { @MainActor in deliver(connection) }
            }
        }

        private func closeConnections() {
            admission.releaseAll()
            access.cancelRequests()
            for entry in connections.values {
                entry.timeout.cancel()
                entry.connection.cancel()
            }
            connections.removeAll()
        }

        private nonisolated static func failure(for error: NWError) -> Failure {
            if case let .posix(code) = error, code == .EADDRINUSE {
                return .portInUse
            }
            return .other
        }

        private nonisolated static func failure(for error: Error) -> Failure {
            (error as? NWError).map(failure(for:)) ?? .other
        }

        private func listenerChanged(_ newState: NWListener.State, _ source: NWListener) {
            if source === closingListener, case .cancelled = newState {
                closingListener = nil
                if startsOnceClosed {
                    startsOnceClosed = false
                    start()
                }
            }
            guard source === listener else { return }
            switch newState {
            case .ready:
                state = .listening(port: source.port?.rawValue ?? port)
            case let .waiting(error):
                // Usually the port is taken. The listener stays, so the state moves to
                // `.listening` by itself if the port frees up. Settings says Local Control is
                // off meanwhile, so nothing accepted while it was ready stays open.
                Self.logger.error("Local Control is waiting: \(error.localizedDescription, privacy: .public)")
                closeConnections()
                state = .failed(Self.failure(for: error))
            case let .failed(error):
                Self.logger.error("Local Control stopped: \(error.localizedDescription, privacy: .public)")
                stop()
                closingListener = nil // It never served, so a later start need not wait for it.
                state = .failed(Self.failure(for: error))
            default:
                break
            }
        }

        func accept(_ connection: NWConnection, from source: NWListener) {
            let id = ObjectIdentifier(connection)
            guard source === listener, case let .listening(boundPort) = state,
                  connections[id] == nil, admission.admit(id)
            else {
                if connections[id] == nil {
                    admission.release(id)
                }
                connection.cancel()
                return
            }
            let timeout = Self.makeTimeout(for: connection)
            let address = LocalControlConnectionAddress(client: connection.endpoint, serverPort: boundPort)
            connections[id] = Entry(
                connection: connection, listener: ObjectIdentifier(source), port: boundPort, timeout: timeout,
                deadline: .now + .seconds(requestTimeout), address: address
            )
            connection.stateUpdateHandler = { [weak self] newState in
                switch newState {
                case .cancelled, .failed:
                    Task { @MainActor in self?.connectionEnded(connection) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + requestTimeout, execute: timeout)
            Self.look(unless: timeout, on: lookupQueue) { [lookup] in
                address.flatMap(lookup.find)
            } then: { [weak self] process in
                self?.found(process, behind: connection)
            }
        }

        /// Runs `work` on `queue`, unless the connection gave its slot back while it waited there,
        /// which cancels `timeout`. Built outside the main actor for the same reason as the timeout
        /// below.
        private nonisolated static func look<Result: Sendable>(
            unless timeout: DispatchWorkItem,
            on queue: DispatchQueue,
            _ work: @escaping @Sendable () -> Result?,
            then: @escaping @MainActor (Result?) -> Void
        ) {
            // Dispatch objects may be used from any thread; this one is only asked if it is cancelled.
            nonisolated(unsafe) let timeout = timeout
            queue.async {
                guard !timeout.isCancelled else { return }
                let result = work()
                Task { @MainActor in then(result) }
            }
        }

        /// Starts reading from a connection of this user, and closes any other one unread.
        private func found(_ process: LocalControlProcess?, behind connection: NWConnection) {
            let id = ObjectIdentifier(connection)
            guard connections[id]?.connection === connection else { return }
            guard let process else {
                connectionEnded(connection)
                return
            }
            let program = process.programPath ?? "pid \(process.pid)"
            let approved = access.apps.contains { $0.programPath == process.programPath }
            guard admission.verify(id, program: program, approved: approved) else {
                connectionEnded(connection)
                return
            }
            connections[id]?.process = process
            Self.receive(on: connection, buffer: Data()) { [weak self] request in
                self?.received(request, on: connection)
            }
        }

        /// Answers a request that is refused whoever sent it. Checks the program behind any other
        /// first. The whole request is here by now, so nothing the process does after the check can
        /// change what was asked.
        private func received(_ request: LocalControlRequest, on connection: NWConnection) {
            guard let entry = liveEntry(for: connection), let process = entry.process, let address = entry.address
            else {
                connection.cancel()
                return
            }
            if let refusal = LocalControlRouter.refusal(of: request, port: entry.port, access: access) {
                Self.send(refusal, on: connection)
                return
            }
            // Whether another process holds the socket matters only to a key that is handed out a
            // second time. That search has a queue of its own, so no other request waits for it. If
            // the key is handed out between here and the answer, the answer is that it wasn't checked.
            let again = LocalControlRouter.asksForAKeyAgain(request, access: access)
            Self.look(unless: entry.timeout, on: again ? holderQueue : lookupQueue) { [lookup] in
                lookup.check(process, address, checkingHolders: again)
            } then: { [weak self] peer in
                guard let peer, let response = self?.answer(request, on: connection, from: peer) else {
                    connection.cancel()
                    return
                }
                Self.send(response, on: connection)
            }
        }

        /// The timeout's work item. It runs on the network queue, so it is built outside the main
        /// actor: a closure made inside a main-actor method inherits that isolation, and running
        /// it on another queue traps.
        private nonisolated static func makeTimeout(for connection: NWConnection) -> DispatchWorkItem {
            DispatchWorkItem { connection.cancel() }
        }

        /// The response to a whole request from `peer`, or nil when `connection` no longer holds a
        /// slot with the listener running now, or its deadline has passed. That drops a request
        /// that was queued, or whose connection was still open, when `stop()` ran or the timeout
        /// fired. The app's key is checked here too, so removing an app counts for connections it
        /// has open.
        func answer(
            _ request: LocalControlRequest, on connection: NWConnection, from peer: LocalControlPeer
        ) -> LocalControlResponse? {
            guard let entry = liveEntry(for: connection) else { return nil }
            return LocalControlRouter.respond(
                to: request, port: entry.port, displays: displays, access: access, peer: peer
            )
        }

        /// The connection's entry, if the running listener accepted it and its deadline hasn't passed.
        private func liveEntry(for connection: NWConnection) -> Entry? {
            guard let entry = connections[ObjectIdentifier(connection)], entry.connection === connection,
                  let listener, entry.listener == ObjectIdentifier(listener),
                  ContinuousClock.now < entry.deadline
            else { return nil }
            return entry
        }

        /// Gives a connection's slot back. A connection can report its end more than once
        /// (`.failed`, then `.cancelled`); only the first call counts.
        func connectionEnded(_ connection: NWConnection) {
            let id = ObjectIdentifier(connection)
            guard let entry = connections[id], entry.connection === connection else { return }
            connections[id] = nil
            admission.release(id)
            entry.timeout.cancel()
            connection.cancel()
        }

        /// Reads until a whole request has arrived and hands it to `then` on the main actor. Closes
        /// the connection when none comes.
        private nonisolated static func receive(
            on connection: NWConnection,
            buffer: Data,
            then: @escaping @MainActor (LocalControlRequest) -> Void
        ) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                var buffer = buffer
                if let data {
                    buffer.append(data)
                }
                switch LocalControlHTTP.parse(buffer) {
                case let .complete(request):
                    Task { @MainActor in then(request) }
                case .invalid:
                    send(.error(400, "bad_request"), on: connection)
                case .incomplete:
                    if error != nil || isComplete {
                        connection.cancel()
                    } else {
                        receive(on: connection, buffer: buffer, then: then)
                    }
                }
            }
        }

        private nonisolated static func send(_ response: LocalControlResponse, on connection: NWConnection) {
            connection.send(content: response.serialized, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
#endif
