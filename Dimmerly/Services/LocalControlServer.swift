//
//  LocalControlServer.swift
//  Dimmerly
//
//  Local Control: an opt-in HTTP API on 127.0.0.1 that lets other apps on this Mac,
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
                return data.count > maximumHeadBytes ? .invalid : .incomplete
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

        static func json(_ status: Int, _ value: some Encodable) -> Self {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return Self(status: status, body: (try? encoder.encode(value)) ?? Data("{}".utf8))
        }

        static func error(_ status: Int, _ code: String) -> Self {
            json(status, ["error": code])
        }

        var serialized: Data {
            let head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
                + "Content-Type: application/json\r\n"
                + "Content-Length: \(body.count)\r\n"
                + "Cache-Control: no-store\r\n"
                + "Connection: close\r\n\r\n"
            return Data(head.utf8) + body
        }

        private static func reason(_ status: Int) -> String {
            switch status {
            case 200: "OK"
            case 400: "Bad Request"
            case 403: "Forbidden"
            case 404: "Not Found"
            case 405: "Method Not Allowed"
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
        /// Percent, 10–100 (Dimmerly keeps every display at least 10 % bright).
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

    /// The API, version 1:
    ///
    /// - `GET /v1/displays` → `{"version": 1, "displays": [LocalControlDisplay]}`
    /// - `PUT /v1/displays/{uuid}` with `{"brightness": 0–100}` → the display after the change
    ///
    /// Every request must name this server in `Host` (`127.0.0.1:port` or `localhost:port`) and
    /// carry no `Origin`. Browsers send `Origin` with every cross-site request a page can make
    /// here, so a web page cannot use the API, and the `Host` check defeats DNS rebinding.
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

        static func respond(
            to request: LocalControlRequest,
            port: UInt16,
            displays: LocalControlDisplays
        ) -> LocalControlResponse {
            guard request.headers["origin"] == nil else { return .error(403, "origin_not_allowed") }
            let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
            guard let host = request.headers["host"]?.lowercased(), hosts.contains(host) else {
                return .error(403, "host_not_allowed")
            }
            let path = request.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
            let parts = path.split(separator: "/")
            guard parts.count >= 2, parts.count <= 3, parts[0] == "v1", parts[1] == "displays" else {
                return .error(404, "not_found")
            }
            if parts.count == 2 {
                guard request.method == "GET" else { return .error(405, "method_not_allowed") }
                return .json(200, DisplayList(version: version, displays: displays.localControlDisplays))
            }
            guard request.method == "PUT" else { return .error(405, "method_not_allowed") }
            guard let change = try? JSONDecoder().decode(BrightnessChange.self, from: request.body),
                  let brightness = change.brightness, brightness.isFinite, (0 ... 100).contains(brightness)
            else { return .error(400, "invalid_brightness") }
            guard let display = displays.setLocalControlBrightness(brightness, forUUID: String(parts[2])) else {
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
            guard let display = displays.first(where: {
                Self.displayUUID(for: $0.id)?.caseInsensitiveCompare(uuid) == .orderedSame
            }) else { return nil }
            setBrightness(for: display.id, to: percent / 100)
            return displays.first(where: { $0.id == display.id }).flatMap(Self.localControlDisplay)
        }

        private static func localControlDisplay(_ display: ExternalDisplay) -> LocalControlDisplay? {
            guard let uuid = displayUUID(for: display.id) else { return nil }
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

    // MARK: - Server

    /// Listens on 127.0.0.1 while `AppSettings.localControlEnabled` is on. Off by default.
    @MainActor
    @Observable
    final class LocalControlServer {
        static let shared = LocalControlServer()
        nonisolated static let defaultPort: UInt16 = 47321

        enum State: Equatable {
            case stopped
            case starting
            case listening(port: UInt16)
            /// The port could not be opened, usually because another app holds it.
            case failed
        }

        private(set) var state = State.stopped

        private static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "LocalControl")
        /// A connection that has not sent a whole request by then is closed.
        nonisolated static let requestTimeout: TimeInterval = 5
        private static let maximumConnections = 16

        @ObservationIgnored private let displays: LocalControlDisplays
        @ObservationIgnored private let port: UInt16
        @ObservationIgnored private let queue = DispatchQueue(label: "rs.in.olujic.dimmerly.local-control")
        @ObservationIgnored private var listener: NWListener?
        @ObservationIgnored private var openConnections = 0

        init(displays: LocalControlDisplays? = nil, port: UInt16 = LocalControlServer.defaultPort) {
            self.displays = displays ?? BrightnessManager.shared
            self.port = port
        }

        /// Starts or stops the server with `settings.localControlEnabled`, now and on every change.
        func follow(_ settings: AppSettings) {
            if settings.localControlEnabled {
                start()
            } else {
                stop()
            }
            withObservationTracking {
                _ = settings.localControlEnabled
            } onChange: { [weak self] in
                Task { @MainActor in self?.follow(settings) }
            }
        }

        func start() {
            guard listener == nil else { return }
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
                state = .failed
                return
            }
            self.listener = listener
            state = .starting
            listener.stateUpdateHandler = { [weak self] newState in
                Task { @MainActor in self?.listenerChanged(newState, listener) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: queue)
        }

        func stop() {
            listener?.cancel()
            listener = nil
            state = .stopped
        }

        private func listenerChanged(_ newState: NWListener.State, _ source: NWListener) {
            guard source === listener else { return }
            switch newState {
            case .ready:
                state = .listening(port: source.port?.rawValue ?? port)
            case let .failed(error):
                Self.logger.error("Local Control stopped: \(error.localizedDescription, privacy: .public)")
                source.cancel()
                listener = nil
                state = .failed
            default:
                break
            }
        }

        private func accept(_ connection: NWConnection) {
            guard listener != nil, case let .listening(boundPort) = state,
                  openConnections < Self.maximumConnections
            else {
                connection.cancel()
                return
            }
            openConnections += 1
            connection.stateUpdateHandler = { [weak self] newState in
                switch newState {
                case .cancelled, .failed:
                    Task { @MainActor in self?.openConnections -= 1 }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + Self.requestTimeout) { connection.cancel() }
            Self.receive(on: connection, buffer: Data()) { [weak self] request in
                guard let self else { return .error(403, "stopped") }
                return LocalControlRouter.respond(to: request, port: boundPort, displays: displays)
            }
        }

        /// Reads until a whole request has arrived, answers it on the main actor, then closes.
        private nonisolated static func receive(
            on connection: NWConnection,
            buffer: Data,
            respond: @escaping @MainActor (LocalControlRequest) -> LocalControlResponse
        ) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                var buffer = buffer
                if let data {
                    buffer.append(data)
                }
                switch LocalControlHTTP.parse(buffer) {
                case let .complete(request):
                    Task { @MainActor in
                        let response = respond(request)
                        connection.send(content: response.serialized, completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                    }
                case .invalid:
                    send(.error(400, "bad_request"), on: connection)
                case .incomplete:
                    if error != nil || isComplete {
                        connection.cancel()
                    } else {
                        receive(on: connection, buffer: buffer, respond: respond)
                    }
                }
            }
        }

        private nonisolated static func send(_ response: LocalControlResponse, on connection: NWConnection) {
            connection.send(content: response.serialized, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
#endif
