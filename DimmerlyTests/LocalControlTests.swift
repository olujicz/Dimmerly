//
//  LocalControlTests.swift
//  DimmerlyTests
//

// swiftlint:disable file_length

#if !APPSTORE
    @testable import Dimmerly
    import Network
    import os
    import XCTest

    @MainActor
    private final class FakeDisplays: LocalControlDisplays {
        var localControlDisplays = [
            LocalControlDisplay(
                uuid: "3F443FF9-07FC-47CC-8AAA-EC03D66242E8", name: "PHL 276E8V", brightness: 66, builtIn: false
            ),
        ]
        var writes: [(Double, String)] = []

        func setLocalControlBrightness(_ percent: Double, forUUID uuid: String) -> LocalControlDisplay? {
            writes.append((percent, uuid))
            guard let index = localControlDisplays.firstIndex(where: {
                $0.uuid.caseInsensitiveCompare(uuid) == .orderedSame
            }) else { return nil }
            let old = localControlDisplays[index]
            let updated = LocalControlDisplay(
                uuid: old.uuid, name: old.name, brightness: Int(max(10, percent).rounded()), builtIn: old.builtIn
            )
            localControlDisplays[index] = updated
            return updated
        }
    }

    private extension LocalControlConnectionAddress {
        static let example = Self(clientAddress: 1, clientPort: 2, serverAddress: 1, serverPort: 3)
    }

    private extension LocalControlLookup {
        /// Finds the process `find` returns behind every connection. It runs an unidentified program.
        static func finding(_ find: @escaping @Sendable () -> pid_t?) -> Self {
            Self(
                processes: { find().map { [$0] } ?? [] },
                socket: { _, _ in .init(closesOnExec: true) },
                token: { _ in Data([1]) },
                programPath: { _ in "/usr/bin/curl" },
                signature: { _ in .unidentified }
            )
        }
    }

    private extension LocalControlLookup {
        /// Finds a process behind every connection, each one running a program of its own.
        static func eachInItsOwnProgram() -> Self {
            @Sendable func counting(_ count: inout Int) -> Int {
                count += 1
                return count
            }
            let next = OSAllocatedUnfairLock(initialState: 0)
            return Self(
                processes: { [10] },
                socket: { _, _ in .init(closesOnExec: true) },
                token: { _ in Data([1]) },
                programPath: { _ in "/Applications/App\(next.withLock(counting)).app/Contents/MacOS/App" },
                signature: { _ in .unidentified }
            )
        }
    }

    @MainActor
    final class LocalControlTests: XCTestCase {
        private let uuid = "3F443FF9-07FC-47CC-8AAA-EC03D66242E8"
        private let port: UInt16 = 47321
        private var fixture: LocalControlAccessFixture!
        /// The key of an app the user approved.
        private var key = ""

        override func setUp() async throws {
            fixture = try LocalControlAccessFixture()
            // These tests connect from the test host, which has no developer identity.
            key = try fixture.approve(from: .tool)
        }

        override func tearDown() async throws {
            fixture.cleanUp()
            fixture = nil
        }

        private func request(
            _ method: String,
            _ path: String,
            headers: [String: String] = ["host": "127.0.0.1:47321"],
            body: String = ""
        ) -> LocalControlRequest {
            let headers = ["authorization": "Bearer \(key)"].merging(headers) { $1 }
            return LocalControlRequest(method: method, path: path, headers: headers, body: Data(body.utf8))
        }

        private func json(_ response: LocalControlResponse) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        }

        // MARK: Parsing

        func testParsesARequestWithABody() {
            let raw = "PUT /v1/displays/x HTTP/1.1\r\nHost: 127.0.0.1:47321\r\nContent-Length: 17\r\n\r\n"
                + "{\"brightness\":40}"
            XCTAssertEqual(LocalControlHTTP.parse(Data(raw.utf8)), .complete(LocalControlRequest(
                method: "PUT",
                path: "/v1/displays/x",
                headers: ["host": "127.0.0.1:47321", "content-length": "17"],
                body: Data("{\"brightness\":40}".utf8)
            )))
        }

        func testWaitsForTheRestOfAPartialRequest() {
            XCTAssertEqual(LocalControlHTTP.parse(Data("GET /v1/displays HTTP/1.1\r\nHost: x".utf8)), .incomplete)
            let partialBody = "PUT /v1/displays/x HTTP/1.1\r\nContent-Length: 17\r\n\r\n{\"bri"
            XCTAssertEqual(LocalControlHTTP.parse(Data(partialBody.utf8)), .incomplete)
        }

        func testRefusesMalformedOrOversizedRequests() {
            let cases = [
                "GARBAGE\r\n\r\n",
                "GET /v1/displays HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
                "PUT /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n",
                "PUT /x HTTP/1.1\r\nContent-Length: 999999\r\n\r\n",
                "GET /x HTTP/1.1\r\nNoColon\r\n\r\n",
            ]
            for raw in cases {
                XCTAssertEqual(LocalControlHTTP.parse(Data(raw.utf8)), .invalid, raw)
            }
            let endless = Data(("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 9000)).utf8)
            XCTAssertEqual(LocalControlHTTP.parse(endless), .invalid)
        }

        func testAcceptsAHeadAtTheLimitWhenTheTerminatorArrivesInPieces() {
            let prefix = "GET /v1/displays HTTP/1.1\r\nHost: 127.0.0.1:47321\r\nX: "
            let filler = String(repeating: "a", count: LocalControlHTTP.maximumHeadBytes - prefix.utf8.count)
            let head = prefix + filler
            XCTAssertEqual(head.utf8.count, LocalControlHTTP.maximumHeadBytes)
            for partial in ["", "\r", "\r\n", "\r\n\r"] {
                let parsed = LocalControlHTTP.parse(Data((head + partial).utf8))
                XCTAssertEqual(parsed, .incomplete, partial.debugDescription)
            }
            guard case .complete = LocalControlHTTP.parse(Data((head + "\r\n\r\n").utf8)) else {
                return XCTFail("A head of exactly the limit is valid")
            }
            let overLimit = LocalControlHTTP.parse(Data((head + "aaaa").utf8))
            XCTAssertEqual(overLimit, .invalid, "over the limit with no terminator")
        }

        // MARK: Routes

        func testListsDisplays() throws {
            let response = LocalControlRouter.respond(
                to: request("GET", "/v1/displays"),
                port: port, displays: FakeDisplays(), access: fixture.access, peer: .omniWM
            )
            XCTAssertEqual(response.status, 200)
            let body = try json(response)
            XCTAssertEqual(body["version"] as? Int, 1)
            let first = try XCTUnwrap((body["displays"] as? [[String: Any]])?.first)
            XCTAssertEqual(first["uuid"] as? String, uuid)
            XCTAssertEqual(first["brightness"] as? Int, 66)
            XCTAssertEqual(first["builtIn"] as? Bool, false)
        }

        func testSetsBrightnessAndAnswersWithTheResult() throws {
            let displays = FakeDisplays()
            let response = LocalControlRouter.respond(
                to: request("PUT", "/v1/displays/\(uuid.lowercased())", body: "{\"brightness\": 5}"),
                port: port, displays: displays, access: fixture.access, peer: .omniWM
            )
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(try json(response)["brightness"] as? Int, 10, "Dimmerly's 10 % floor is reported back")
            XCTAssertEqual(displays.writes.first?.0, 5)
        }

        func testAcceptsLocalhostAndIgnoresAQueryString() {
            let response = LocalControlRouter.respond(
                to: request("GET", "/v1/displays?from=bar", headers: ["host": "localhost:47321"]),
                port: port, displays: FakeDisplays(), access: fixture.access, peer: .omniWM
            )
            XCTAssertEqual(response.status, 200)
        }

        func testRefusesBrowserPagesAndForeignHosts() {
            let displays = FakeDisplays()
            let cases: [[String: String]] = [
                ["host": "127.0.0.1:47321", "origin": "https://example.com"],
                ["host": "127.0.0.1:47321", "origin": "null"],
                ["host": "127.0.0.1:47321", "sec-fetch-site": "cross-site"],
                ["host": "127.0.0.1:47321", "sec-fetch-site": "same-origin"],
                ["host": "localhost:47321", "sec-fetch-site": "none"],
                ["host": "evil.example:47321"],
                ["host": "127.0.0.1:8080"],
                [:],
            ]
            for headers in cases {
                let response = LocalControlRouter.respond(
                    to: request("PUT", "/v1/displays/\(uuid)", headers: headers, body: "{\"brightness\": 50}"),
                    port: port, displays: displays, access: fixture.access, peer: .omniWM
                )
                XCTAssertEqual(response.status, 403, "\(headers)")
            }
            XCTAssertTrue(displays.writes.isEmpty)
        }

        func testRefusesAGetThatCarriesSecFetchSite() {
            for value in ["cross-site", "same-site", "same-origin", "none"] {
                let response = LocalControlRouter.respond(
                    to: request("GET", "/v1/displays", headers: ["host": "127.0.0.1:47321", "sec-fetch-site": value]),
                    port: port, displays: FakeDisplays(), access: fixture.access, peer: .omniWM
                )
                XCTAssertEqual(response.status, 403, value)
            }
        }

        func testRefusesBadBrightnessValues() {
            let bodies = ["", "{}", "{\"brightness\": 101}", "{\"brightness\": -1}", "{\"brightness\": \"50\"}", "[50]"]
            for body in bodies {
                let response = LocalControlRouter.respond(
                    to: request("PUT", "/v1/displays/\(uuid)", body: body),
                    port: port, displays: FakeDisplays(), access: fixture.access, peer: .omniWM
                )
                XCTAssertEqual(response.status, 400, body)
            }
        }

        func testAnswersUnknownDisplaysPathsAndMethods() {
            let displays = FakeDisplays()
            XCTAssertEqual(LocalControlRouter.respond(
                to: request("PUT", "/v1/displays/NOPE", body: "{\"brightness\": 50}"),
                port: port, displays: displays, access: fixture.access, peer: .omniWM
            ).status, 404)
            func status(_ method: String, _ path: String) -> Int {
                LocalControlRouter.respond(
                    to: request(method, path), port: port, displays: displays, access: fixture.access, peer: .omniWM
                ).status
            }
            XCTAssertEqual(status("GET", "/v2/displays"), 404)
            XCTAssertEqual(status("DELETE", "/v1/displays"), 405)
            XCTAssertEqual(status("GET", "/v1/displays/\(uuid)"), 405)
        }

        // MARK: Server

        func testServesRequestsOnLoopbackWhileOn() async throws {
            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: 0)
            server.start()
            defer { server.stop() }
            var boundPort: UInt16?
            for _ in 0 ..< 100 {
                if case let .listening(port) = server.state {
                    boundPort = port; break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let port = try XCTUnwrap(boundPort)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays/\(uuid)"))
            var put = URLRequest(url: url)
            put.httpMethod = "PUT"
            put.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            put.httpBody = Data("{\"brightness\": 42}".utf8)
            let (data, response) = try await URLSession.shared.data(for: put)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let display = try JSONDecoder().decode(LocalControlDisplay.self, from: data)
            XCTAssertEqual(display.brightness, 42)

            server.stop()
            XCTAssertEqual(server.state, .stopped)
        }

        func testFollowsTheSetting() async throws {
            let suite = "LocalControlTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = AppSettings(defaults: defaults)
            XCTAssertFalse(settings.localControlEnabled, "Local Control is off until the user turns it on")

            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: 0)
            defer { server.stop() }
            server.follow(settings)
            XCTAssertEqual(server.state, .stopped)
            settings.localControlEnabled = true
            for _ in 0 ..< 100 where server.state == .stopped {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotEqual(server.state, .stopped)
            XCTAssertTrue(AppSettings(defaults: defaults).localControlEnabled, "The choice is saved")
        }

        // MARK: Connection lifetime

        private func listeningPort(of server: LocalControlServer) async throws -> UInt16 {
            server.start()
            try await waitUntil("the server to listen") {
                if case .listening = server.state {
                    return true
                }
                return false
            }
            guard case let .listening(port) = server.state else { throw CocoaError(.featureUnsupported) }
            return port
        }

        private func waitUntil(_ what: String, timeout: Double = 5, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if Date() > deadline {
                    return XCTFail("Timed out waiting for \(what)")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        private func startedServer(
            displays: LocalControlDisplays, port: UInt16 = 0
        ) async throws -> (server: LocalControlServer, port: UInt16) {
            let server = LocalControlServer(access: fixture.access, displays: displays, port: port)
            server.start()
            try await waitUntil("the server to listen") {
                if case .listening = server.state {
                    return true
                }
                return false
            }
            guard case let .listening(bound) = server.state else { throw XCTSkip("not listening") }
            return (server, bound)
        }

        /// A client connection that is ready to send.
        private func connect(to port: UInt16) async throws -> NWConnection {
            let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let ready = expectation(description: "client ready")
            client.stateUpdateHandler = { state in
                if case .ready = state {
                    ready.fulfill()
                }
            }
            client.start(queue: .global())
            await fulfillment(of: [ready], timeout: 5)
            return client
        }

        private func send(_ text: String, on client: NWConnection) async {
            await withCheckedContinuation { continuation in
                client.send(content: Data(text.utf8), completion: .contentProcessed { _ in continuation.resume() })
            }
        }

        /// Everything the server sends until it ends the connection, which it must do in time.
        private func readToEnd(_ client: NWConnection, within limit: Duration = .seconds(20)) async -> Data {
            var all = Data()
            let end = ContinuousClock.now + limit
            let deadline = Task {
                try await Task.sleep(until: end)
                client.cancel() // Ends the receive below.
            }
            defer {
                deadline.cancel()
                XCTAssertLessThan(ContinuousClock.now, end, "The server didn't end the connection")
            }
            while true {
                let (data, ended) = await withCheckedContinuation { continuation in
                    client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                        continuation.resume(returning: (data ?? Data(), isComplete || error != nil))
                    }
                }
                all.append(data)
                if ended {
                    return all
                }
            }
        }

        private var putHead: String {
            "PUT /v1/displays/\(uuid) HTTP/1.1\r\nHost: 127.0.0.1:47321\r\nContent-Length: 17\r\n\r\n"
        }

        func testStopClosesAnOpenConnectionBeforeItsRequestCompletes() async throws {
            let displays = FakeDisplays()
            let (server, port) = try await startedServer(displays: displays)
            defer { server.stop() }
            let client = try await connect(to: port)
            defer { client.cancel() }
            await send(
                "PUT /v1/displays/\(uuid) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 17\r\n\r\n",
                on: client
            )
            try await waitUntil("the server to hold the connection") { server.connectionsForTesting.count == 1 }

            server.stop()
            XCTAssertEqual(server.openConnectionCount, 0)
            await send("{\"brightness\":40}", on: client)
            let reply = await readToEnd(client)
            XCTAssertTrue(reply.isEmpty, "No reply once Local Control is off")
            XCTAssertTrue(displays.writes.isEmpty)
        }

        func testARequestQueuedBeforeStopIsDroppedAfterIt() async throws {
            let displays = FakeDisplays()
            let (server, port) = try await startedServer(displays: displays)
            defer { server.stop() }
            let client = try await connect(to: port)
            defer { client.cancel() }
            await send(putHead, on: client)
            try await waitUntil("the server to hold the connection") { server.connectionsForTesting.count == 1 }
            let accepted = try XCTUnwrap(server.connectionsForTesting.first)
            let queued = LocalControlRequest(
                method: "PUT", path: "/v1/displays/\(uuid)",
                headers: ["host": "127.0.0.1:\(port)", "authorization": "Bearer \(key)"],
                body: Data("{\"brightness\":40}".utf8)
            )
            XCTAssertEqual(server.answer(queued, on: accepted, from: .tool)?.status, 200, "Answered while it is on")

            server.stop()
            XCTAssertNil(server.answer(queued, on: accepted, from: .tool), "Queued before stop(), so dropped")
            XCTAssertEqual(displays.writes.count, 1)
        }

        func testAnOldConnectionAndAnOldListenerCannotActForTheNextListener() async throws {
            let displays = FakeDisplays()
            let (server, port) = try await startedServer(displays: displays)
            defer { server.stop() }
            let client = try await connect(to: port)
            defer { client.cancel() }
            await send(putHead, on: client)
            try await waitUntil("the server to hold the connection") { server.connectionsForTesting.count == 1 }
            let accepted = try XCTUnwrap(server.connectionsForTesting.first)
            let oldListener = try XCTUnwrap(server.listenerForTesting)

            server.stop()
            server.start()
            try await waitUntil("the second listener") {
                if case .listening = server.state {
                    return true
                }
                return false
            }
            let request = LocalControlRequest(
                method: "GET", path: "/v1/displays", headers: [:], body: Data()
            )
            XCTAssertNil(server.answer(request, on: accepted, from: .tool), "From before the restart, so not live")

            // A callback from the old listener, arriving after the new one is listening.
            let lateEndpoint = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
            let late = NWConnection(host: "127.0.0.1", port: lateEndpoint, using: .tcp)
            server.accept(late, from: oldListener)
            XCTAssertEqual(server.openConnectionCount, 0, "The old listener's connection is not accepted")
        }

        func testASlotIsReleasedOnceWhenAConnectionFailsThenCancels() async throws {
            let (server, port) = try await startedServer(displays: FakeDisplays())
            defer { server.stop() }
            let first = try await connect(to: port)
            let second = try await connect(to: port)
            defer { first.cancel(); second.cancel() }
            await send(putHead, on: first)
            await send(putHead, on: second)
            try await waitUntil("two held connections") { server.connectionsForTesting.count == 2 }

            let target = try XCTUnwrap(server.connectionsForTesting.first)
            server.connectionEnded(target) // .failed
            server.connectionEnded(target) // then .cancelled
            XCTAssertEqual(server.openConnectionCount, 1, "One connection left, not zero or negative")
        }

        func testTheConnectionCapHoldsAfterADoubleRelease() async throws {
            // Far longer than the test, so no slot comes back by itself.
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600,
                lookup: .eachInItsOwnProgram()
            )
            defer { server.stop() }
            let port = try await listeningPort(of: server)
            let full = LocalControlServer.maximumConnections
            var clients: [NWConnection] = []
            defer { clients.forEach { $0.cancel() } }
            for held in 1 ... full {
                try await clients.append(connect(to: port))
                try await waitUntil("connection \(held) to be verified") { server.connectionsForTesting.count == held }
            }
            try await waitUntil("a full house") { server.openConnectionCount == full }

            // A connection the server turns away. It may close before the client calls it ready,
            // so only its end is waited for.
            func turnedAway() async -> Data {
                let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
                clients.append(client)
                client.start(queue: .global())
                return await readToEnd(client)
            }
            let refused = await turnedAway()
            XCTAssertTrue(refused.isEmpty, "The 17th connection is closed")
            XCTAssertEqual(server.openConnectionCount, full)

            try await waitUntil("every process to be found") { server.connectionsForTesting.count == full }
            let target = try XCTUnwrap(server.connectionsForTesting.first)
            server.connectionEnded(target)
            server.connectionEnded(target)
            XCTAssertEqual(server.openConnectionCount, full - 1)
            try await clients.append(connect(to: port))
            try await waitUntil("the freed slot to be used") { server.openConnectionCount == full }
            let overflow = await turnedAway()
            XCTAssertTrue(overflow.isEmpty, "Still capped at 16")
            XCTAssertEqual(server.openConnectionCount, full)
        }

        // MARK: Bursts

        /// The handler turns connections away on the network queue, so a burst makes one task per
        /// connection that has room, not one per connection.
        func testABurstMakesNoMainActorTaskBeyondTheUnverifiedRooms() async throws {
            let admission = LocalControlAdmission(maximumUnverified: 8, maximumVerified: 16, maximumPerProgram: 4)
            let delivered = OSAllocatedUnfairLock(initialState: 0)
            let handler = LocalControlServer.admittingHandler(admission) { _ in
                delivered.withLock { $0 += 1 }
            }
            let endpoint = try XCTUnwrap(NWEndpoint.Port(rawValue: 9))
            let burst = (0 ..< 500).map { _ in NWConnection(host: "127.0.0.1", port: endpoint, using: .tcp) }
            for connection in burst {
                handler(connection)
            }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(delivered.withLock { $0 }, 8)
            XCTAssertEqual(admission.counts.unverified, 8)
            XCTAssertEqual(admission.counts.verified, 0)
        }

        func testAdmissionKeepsTheTwoKindsOfRoomApart() {
            let admission = LocalControlAdmission(maximumUnverified: 2, maximumVerified: 3, maximumPerProgram: 2)
            let ids = (0 ..< 8).map { _ in NWConnection(host: "127.0.0.1", port: 9, using: .tcp) }
                .map(ObjectIdentifier.init)
            XCTAssertTrue(admission.admit(ids[0]))
            XCTAssertTrue(admission.admit(ids[1]))
            XCTAssertTrue(admission.admit(ids[1]), "Asking again takes no second room")
            XCTAssertFalse(admission.admit(ids[2]), "Unverified room is full")
            XCTAssertTrue(admission.verify(ids[0], program: "a"))
            XCTAssertTrue(admission.admit(ids[2]), "A verified connection no longer uses unverified room")
            XCTAssertTrue(admission.verify(ids[1], program: "a"))
            XCTAssertFalse(admission.verify(ids[2], program: "a"), "A program has two")
            XCTAssertEqual(admission.counts.unverified, 0, "The failed one gave its room up")
            XCTAssertFalse(admission.verify(ids[2], program: "b"), "and is gone")
            XCTAssertTrue(admission.admit(ids[3]))
            XCTAssertTrue(admission.verify(ids[3], program: "b"))
            XCTAssertTrue(admission.admit(ids[4]))
            XCTAssertFalse(admission.verify(ids[4], program: "c"), "Verified room is full")
            admission.release(ids[3])
            admission.release(ids[3])
            XCTAssertEqual(admission.counts.verified, 2, "Releasing twice gives back once")
            admission.releaseAll()
            XCTAssertEqual(admission.counts.verified + admission.counts.unverified, 0)
        }

        /// Connections held in their lookup, as when another account floods the port, use their
        /// own few places. The rest are closed unread, and nothing waits behind them.
        func testConnectionsWaitingForTheirLookupAreLimitedAndTheRestAreClosed() async throws {
            let gate = DispatchSemaphore(value: 0)
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600,
                lookup: .finding { gate.wait(); return 10 }
            )
            let unverified = LocalControlServer.maximumUnverifiedConnections
            defer { server.stop(); for _ in 0 ..< unverified {
                gate.signal()
            } }
            let port = try await listeningPort(of: server)
            var clients: [NWConnection] = []
            defer { clients.forEach { $0.cancel() } }
            for _ in 0 ..< unverified {
                try await clients.append(connect(to: port))
            }
            try await waitUntil("the places to fill") { server.slotCountsForTesting.unverified == unverified }
            for _ in 0 ..< 30 {
                let client = try NWConnection(
                    host: "127.0.0.1", port: XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp
                )
                clients.append(client)
                client.start(queue: .global())
                let reply = await readToEnd(client)
                XCTAssertTrue(reply.isEmpty)
            }
            XCTAssertEqual(server.openConnectionCount, unverified)
            XCTAssertEqual(server.slotCountsForTesting.unverified, unverified)
            XCTAssertEqual(server.slotCountsForTesting.verified, 0)
        }

        /// One program, however many connections it opens, leaves the other programs their room.
        func testOneProgramCannotTakeTheRoomOfAnApprovedApp() async throws {
            let opened = OSAllocatedUnfairLock(initialState: 0)
            let greedy = 8
            let lookup = LocalControlLookup(
                processes: { [10] },
                socket: { _, _ in .init(closesOnExec: true) },
                token: { _ in Data([1]) },
                programPath: { _ in
                    let number = opened.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    return number <= greedy ? "/tmp/flood" : "/Applications/Mullion.app/Contents/MacOS/Mullion"
                },
                signature: { _ in .unidentified }
            )
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600, lookup: lookup
            )
            defer { server.stop() }
            let port = try await listeningPort(of: server)
            var clients: [NWConnection] = []
            defer { clients.forEach { $0.cancel() } }
            for _ in 0 ..< greedy {
                try await clients.append(connect(to: port))
                try await waitUntil("the lookup") { opened.withLock { $0 } == clients.count }
            }
            let share = LocalControlServer.maximumConnectionsPerProgram
            try await waitUntil("the flood to be cut to its share") {
                server.openConnectionCount == share && server.slotCountsForTesting.verified == share
            }

            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays"))
            let (_, response) = try await URLSession.shared.data(for: authorized(url))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "The approved app gets through")
        }

        func testReportsAnOccupiedPortAndStartsOnceItIsFree() async throws {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            var closed = false
            defer {
                if !closed {
                    close(fd)
                }
            }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = 0
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(bound, 0)
            XCTAssertEqual(listen(fd, 1), 0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            let taken = UInt16(bigEndian: address.sin_port)

            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: taken)
            defer { server.stop() }
            server.start()
            try await waitUntil("the port conflict") {
                if case .failed = server.state {
                    return true
                }
                return false
            }
            XCTAssertEqual(server.state, .failed(.portInUse))

            close(fd)
            closed = true
            server.stop()
            XCTAssertEqual(server.state, .stopped)
            server.start()
            try await waitUntil("recovery") {
                if case .listening = server.state {
                    return true
                }
                return false
            }
            XCTAssertEqual(server.state, .listening(port: taken))
        }

        // MARK: Real BrightnessManager

        func testTheTenPercentFloorHoldsThroughTheRealBrightnessManager() throws {
            let suite = "LocalControlTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let manager = BrightnessManager(forTesting: true, defaults: defaults)
            manager.displays = [ExternalDisplay(id: 9001, name: "Test", brightness: 0.8, warmth: 0, contrast: 0.5)]
            let resolve: (CGDirectDisplayID) -> String? = { $0 == 9001 ? self.uuid : nil }

            let low = manager.setLocalControlBrightness(0, forUUID: uuid.lowercased(), resolvingUUIDsWith: resolve)
            XCTAssertEqual(low?.brightness, 10)
            XCTAssertEqual(try XCTUnwrap(manager.displays.first).brightness, 0.1, accuracy: 0.0001)

            let mid = manager.setLocalControlBrightness(55, forUUID: uuid, resolvingUUIDsWith: resolve)
            XCTAssertEqual(mid?.brightness, 55)
            XCTAssertNil(manager.setLocalControlBrightness(50, forUUID: "NOPE", resolvingUUIDsWith: resolve))
        }

        // MARK: Timeout and the setting

        /// A server with a short request timeout, listening on a port the system chose.
        private func startedServer(
            displays: LocalControlDisplays, requestTimeout: TimeInterval
        ) async throws -> (server: LocalControlServer, port: UInt16) {
            let server = LocalControlServer(
                access: fixture.access, displays: displays, port: 0, requestTimeout: requestTimeout
            )
            server.start()
            try await waitUntil("the server to listen") {
                if case .listening = server.state {
                    return true
                }
                return false
            }
            guard case let .listening(bound) = server.state else { throw XCTSkip("not listening") }
            return (server, bound)
        }

        func testAnIdleConnectionIsClosedByItsTimeoutAndGivesItsSlotBack() async throws {
            let (server, port) = try await startedServer(displays: FakeDisplays(), requestTimeout: 0.3)
            defer { server.stop() }
            let client = try await connect(to: port)
            defer { client.cancel() }
            await send("GET /v1/dis", on: client)

            // The timeout fires on the network queue. Nothing here depends on seeing the
            // connection while it is open: the client sees it close, and the slot comes back.
            let reply = await readToEnd(client)
            XCTAssertTrue(reply.isEmpty)
            try await waitUntil("the slot to be released") { server.openConnectionCount == 0 }
        }

        func testTheServerStillAnswersAfterAConnectionTimedOut() async throws {
            let (server, port) = try await startedServer(displays: FakeDisplays(), requestTimeout: 2)
            defer { server.stop() }
            let idle = try await connect(to: port)
            defer { idle.cancel() }
            await send("GET /v1/dis", on: idle)
            let reply = await readToEnd(idle)
            XCTAssertTrue(reply.isEmpty, "The idle connection timed out")

            // The follow-up gets a fresh connection and a fresh 2 s budget.
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays"))
            let (_, response) = try await URLSession.shared.data(for: authorized(url))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }

        func testARequestIsRefusedOnceItsDeadlinePassedEvenBeforeCleanupRuns() async throws {
            let displays = FakeDisplays()
            let (server, port) = try await startedServer(displays: displays, requestTimeout: 2)
            defer { server.stop() }
            let client = try await connect(to: port)
            defer { client.cancel() }
            await send(putHead, on: client)
            try await waitUntil("the server to hold the connection") { server.connectionsForTesting.count == 1 }
            let accepted = try XCTUnwrap(server.connectionsForTesting.first)
            let queued = LocalControlRequest(
                method: "PUT", path: "/v1/displays/\(uuid)",
                headers: ["host": "127.0.0.1:\(port)", "authorization": "Bearer \(key)"],
                body: Data("{\"brightness\":40}".utf8)
            )

            // Nothing yields between the check above and here, so the connection is still held.
            // Holding the main actor past the deadline keeps its cleanup from running, as a busy
            // main actor would, while the timeout fires on the network queue.
            usleep(2_500_000)
            XCTAssertEqual(server.openConnectionCount, 1, "Cleanup has not run yet")
            XCTAssertNil(server.answer(queued, on: accepted, from: .tool))
            XCTAssertTrue(displays.writes.isEmpty)
        }

        func testRestartsOnTheSameFixedPortAfterRepeatedOffAndOn() async throws {
            // A port that was free a moment ago.
            let probe = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(probe, $0, &length) }
            }
            let fixed = UInt16(bigEndian: address.sin_port)
            close(probe)
            XCTAssertNotEqual(fixed, 0)

            let suite = "LocalControlTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = AppSettings(defaults: defaults)
            settings.localControlEnabled = true
            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: fixed)
            defer { server.stop() }
            server.follow(settings)
            func waitListening() async throws {
                try await waitUntil("the listener on port \(fixed)") { server.state == .listening(port: fixed) }
            }
            try await waitListening()

            for round in 1 ... 5 {
                settings.localControlEnabled = false
                settings.localControlEnabled = true // straight back on, no yield
                if round.isMultiple(of: 2) {
                    try await Task.sleep(for: .milliseconds(5)) // let the deferred follow run
                }
                try await waitListening()
                // Once it is listening again, toggle after the follow has re-registered.
                settings.localControlEnabled = false
                try await Task.sleep(for: .milliseconds(10))
                settings.localControlEnabled = true
                try await waitListening()
            }

            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixed)/v1/displays"))
            let (_, response) = try await URLSession.shared.data(for: authorized(url))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }

        func testTurningTheSettingOffRevokesAccessWithoutWaiting() async throws {
            let suite = "LocalControlTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = AppSettings(defaults: defaults)
            settings.localControlEnabled = true
            let displays = FakeDisplays()
            let server = LocalControlServer(access: fixture.access, displays: displays, port: 0)
            defer { server.stop() }
            server.follow(settings)
            try await waitUntil("the server to listen") {
                if case .listening = server.state {
                    return true
                }
                return false
            }
            guard case let .listening(port) = server.state else { return XCTFail("not listening") }
            let client = try await connect(to: port)
            defer { client.cancel() }
            await send(putHead, on: client)
            try await waitUntil("the server to hold the connection") { server.connectionsForTesting.count == 1 }
            let accepted = try XCTUnwrap(server.connectionsForTesting.first)
            let queued = LocalControlRequest(
                method: "PUT", path: "/v1/displays/\(uuid)",
                headers: ["host": "127.0.0.1:\(port)", "authorization": "Bearer \(key)"],
                body: Data("{\"brightness\":40}".utf8)
            )

            // Off and straight back on, with no chance for a deferred task to run in between.
            settings.localControlEnabled = false
            settings.localControlEnabled = true
            XCTAssertEqual(server.state, .stopped, "Stopped inside the change itself")
            XCTAssertEqual(server.openConnectionCount, 0)
            XCTAssertNil(server.answer(queued, on: accepted, from: .tool))
            XCTAssertTrue(displays.writes.isEmpty)

            // The deferred follow then starts it again, because the setting is on.
            try await waitUntil("the restart") {
                if case .listening = server.state {
                    return true
                }
                return false
            }
            XCTAssertNil(server.answer(queued, on: accepted, from: .tool), "Still revoked after the restart")
        }
    }

    extension LocalControlTests {
        // MARK: Approval

        private func authorized(_ url: URL) -> URLRequest {
            var request = URLRequest(url: url)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            return request
        }

        func testEveryDisplaysRequestNeedsAKey() {
            let displays = FakeDisplays()
            let requests = [("GET", "/v1/displays"), ("PUT", "/v1/displays/\(uuid)"), ("DELETE", "/v1/displays")]
            for value in ["", "Bearer", "Bearer ", "Basic \(key)", key, "Bearer \(key)0", "Bearer x \(key)"] {
                for (method, path) in requests {
                    let response = LocalControlRouter.respond(
                        to: request(
                            method, path, headers: ["host": "127.0.0.1:47321", "authorization": value],
                            body: "{\"brightness\": 50}"
                        ),
                        port: port, displays: displays, access: fixture.access, peer: .omniWM
                    )
                    XCTAssertEqual(response.status, 401, "\(method) \(value.count)")
                    XCTAssertEqual(response.headers["WWW-Authenticate"], "Bearer")
                }
            }
            XCTAssertTrue(displays.writes.isEmpty)
        }

        /// The whole exchange over a real connection, as a client would make it.
        func testPairsAndSetsBrightnessOverHTTP() async throws {
            let displays = FakeDisplays()
            let (server, port) = try await startedServer(displays: displays)
            defer { server.stop() }
            let base = "http://127.0.0.1:\(port)/v1"
            func send(_ request: URLRequest) async throws -> (Int, [String: Any]) {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = try XCTUnwrap(response as? HTTPURLResponse).statusCode
                return try (status, XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]))
            }
            let list = try URLRequest(url: XCTUnwrap(URL(string: "\(base)/displays")))
            let refused = try await send(list)
            XCTAssertEqual(refused.0, 401, "URLSession hands the 401 to the client")

            var post = try URLRequest(url: XCTUnwrap(URL(string: "\(base)/pairings")))
            post.httpMethod = "POST"
            post.httpBody = Data(#"{"name": "Second"}"#.utf8)
            let created = try await send(post)
            XCTAssertEqual(created.0, 201)
            let id = try XCTUnwrap(created.1["id"] as? String)
            try XCTUnwrap(fixture.prompt.decide)(true)
            let approved = try await send(URLRequest(url: XCTUnwrap(URL(string: "\(base)/pairings/\(id)"))))
            key = try XCTUnwrap(approved.1["key"] as? String)
            let listed = try await send(authorized(XCTUnwrap(list.url)))
            XCTAssertEqual(listed.0, 200)

            var put = try authorized(XCTUnwrap(URL(string: "\(base)/displays/\(uuid)")))
            put.httpMethod = "PUT"
            put.httpBody = Data(#"{"brightness": 42}"#.utf8)
            let changed = try await send(put)
            XCTAssertEqual(changed.0, 200)
            XCTAssertEqual(changed.1["uuid"] as? String, uuid)
            XCTAssertEqual(changed.1["brightness"] as? Int, 42)
            XCTAssertEqual(displays.writes.map(\.0), [42])
            XCTAssertEqual(displays.localControlDisplays.first?.brightness, 42)
            XCTAssertEqual(fixture.access.apps.map(\.name), ["Mullion", "Second"])
        }

        func testRemovingAnAppCountsForAConnectionItAlreadyOpened() async throws {
            let displays = FakeDisplays()
            let (server, port) = try await startedServer(displays: displays)
            defer { server.stop() }
            let client = try await connect(to: port)
            defer { client.cancel() }
            await send(
                "PUT /v1/displays/\(uuid) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
                    + "Authorization: Bearer \(key)\r\nContent-Length: 17\r\n\r\n",
                on: client
            )
            try await waitUntil("the server to hold the connection") { server.connectionsForTesting.count == 1 }
            let accepted = try XCTUnwrap(server.connectionsForTesting.first)
            let queued = LocalControlRequest(
                method: "PUT", path: "/v1/displays/\(uuid)",
                headers: ["host": "127.0.0.1:\(port)", "authorization": "Bearer \(key)"],
                body: Data("{\"brightness\":40}".utf8)
            )

            fixture.access.remove(fixture.access.apps[0].id)
            XCTAssertEqual(server.answer(queued, on: accepted, from: .tool)?.status, 401, "Queued before the removal")
            await send("{\"brightness\":40}", on: client)
            let reply = await readToEnd(client)
            XCTAssertTrue(String(data: reply, encoding: .utf8)?.hasPrefix("HTTP/1.1 401 ") ?? false)
            XCTAssertTrue(displays.writes.isEmpty)
        }

        func testSwitchingOffDropsTheRequestAndItsPromptButKeepsApprovedApps() throws {
            let settings = AppSettings(defaults: fixture.defaults)
            settings.localControlEnabled = true
            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: 0)
            defer { server.stop() }
            server.follow(settings)
            let id = try fixture.start("Other")
            let click = try XCTUnwrap(fixture.prompt.decide)

            settings.localControlEnabled = false
            XCTAssertFalse(fixture.prompt.isShowing, "The prompt closes inside the change itself")
            click(true)
            XCTAssertNil(fixture.access.status(ofRequest: id, from: .omniWM))
            XCTAssertEqual(fixture.access.apps.map(\.name), ["Mullion"])
            XCTAssertNotNil(fixture.access.app(forKey: key), "Approved apps are kept for the next time it is on")
        }

        func testTheSwitchEndsThePauseAfterARefusal() throws {
            let settings = AppSettings(defaults: fixture.defaults)
            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: 0)
            defer { server.stop() }
            server.follow(settings)
            _ = try fixture.start()
            try XCTUnwrap(fixture.prompt.decide)(false)
            XCTAssertEqual(fixture.access.request(name: "Again", from: .omniWM), .paused(retryAfter: 60))
            settings.localControlEnabled = true
            XCTAssertNoThrow(try fixture.start("Again"))
            XCTAssertTrue(fixture.prompt.isShowing)
        }

        // MARK: Other accounts

        /// A server that finds no process of this user behind any connection, as when another
        /// account connects. Even an approved key and a valid request for approval get nothing.
        func testAnotherAccountsConnectionIsClosedUnreadAndAsksNothing() async throws {
            let displays = FakeDisplays()
            let server = LocalControlServer(
                access: fixture.access, displays: displays, port: 0, requestTimeout: 600, lookup: .finding { nil }
            )
            defer { server.stop() }
            let port = try await listeningPort(of: server)
            let asked = fixture.prompt.asked.count
            let pairing = #"{"name":"Mullion"}"#
            for text in [
                "POST /v1/pairings HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
                    + "Content-Length: \(pairing.utf8.count)\r\n\r\n\(pairing)",
                "PUT /v1/displays/\(uuid) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
                    + "Authorization: Bearer \(key)\r\nContent-Length: 17\r\n\r\n{\"brightness\":40}",
            ] {
                let client = try NWConnection(
                    host: "127.0.0.1", port: XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp
                )
                defer { client.cancel() }
                client.start(queue: .global())
                client.send(content: Data(text.utf8), completion: .idempotent)
                let reply = await readToEnd(client)
                XCTAssertTrue(reply.isEmpty)
            }
            try await waitUntil("the slots to be released") { server.openConnectionCount == 0 }
            XCTAssertTrue(displays.writes.isEmpty)
            XCTAssertEqual(fixture.prompt.asked.count, asked)
            // The one waiting request is still free, and nothing was paused.
            XCTAssertNoThrow(try fixture.start("Mine"))
        }

        func testNothingIsAnsweredBeforeTheProcessIsKnown() async throws {
            let displays = FakeDisplays()
            let gate = DispatchSemaphore(value: 0)
            let server = LocalControlServer(
                access: fixture.access, displays: displays, port: 0, requestTimeout: 600,
                lookup: .finding { gate.wait(); return 10 }
            )
            defer { server.stop(); gate.signal() }
            let port = try await listeningPort(of: server)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays"))
            let request = authorized(url)
            async let answer = URLSession.shared.data(for: request)
            try await waitUntil("the connection") { server.openConnectionCount == 1 }
            XCTAssertTrue(server.connectionsForTesting.isEmpty, "The lookup doesn't hold up the main actor")
            gate.signal()
            let (_, response) = try await answer
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }

        func testAConnectionThatLostItsSlotIsNotLookedUp() async throws {
            let gate = DispatchSemaphore(value: 0)
            let lookups = OSAllocatedUnfairLock(initialState: 0)
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600,
                lookup: .finding {
                    lookups.withLock { $0 += 1 }
                    gate.wait()
                    return 10
                }
            )
            // Enough for every lookup, so none is left waiting if the test fails early.
            defer { server.stop(); for _ in 0 ..< 3 {
                gate.signal()
            } }
            var port = try await listeningPort(of: server)
            let first = try await connect(to: port)
            defer { first.cancel() }
            try await waitUntil("the first lookup") { lookups.withLock { $0 } == 1 }
            let second = try await connect(to: port)
            defer { second.cancel() }
            try await waitUntil("the second connection") { server.openConnectionCount == 2 }
            server.stop()

            port = try await listeningPort(of: server)
            let third = try await connect(to: port)
            defer { third.cancel() }
            try await waitUntil("the third connection") { server.openConnectionCount == 1 }
            gate.signal()
            gate.signal()
            // Lookups run in order, so the second one's turn is over by now.
            try await waitUntil("the third lookup") { server.connectionsForTesting.count == 1 }
            XCTAssertEqual(lookups.withLock { $0 }, 2, "The first and the third")
        }

        /// The connection must still be held, by the same program, once the path is known.
        func testAProcessThatNoLongerHoldsTheConnectionIsNotItsPeer() {
            /// Which process holds the connection, and process 10's token, at each look.
            func find(
                _ holders: [pid_t?], tokens: [UInt8] = [1], path: String? = "/usr/bin/curl"
            ) -> LocalControlProcess? {
                let looks = OSAllocatedUnfairLock(initialState: (holder: 0, token: 0))
                var lookup = LocalControlLookup.finding { 10 }
                lookup.processes = { [10, 20] }
                lookup.socket = { pid, _ in
                    let look = looks.withLock { $0.holder += 1; return $0.holder - 1 }
                    let holder = holders[min(look, holders.count - 1)]
                    return holder == pid ? .init(closesOnExec: true) : nil
                }
                lookup.token = { pid in
                    guard pid == 10 else { return Data([20]) }
                    let look = looks.withLock { $0.token += 1; return $0.token - 1 }
                    return Data([tokens[min(look, tokens.count - 1)]])
                }
                lookup.programPath = { $0 == Data([20]) ? "/usr/bin/ssh" : path }
                return lookup.find(.example)
            }
            let curl = LocalControlProcess(pid: 10, token: Data([1]), programPath: "/usr/bin/curl")
            let ssh = LocalControlProcess(pid: 20, token: Data([20]), programPath: "/usr/bin/ssh")
            XCTAssertEqual(find([10]), curl)
            XCTAssertNil(find([10, nil]), "First a match, then none")
            XCTAssertEqual(find([10, 20]), ssh, "Another process has it")
            XCTAssertNil(find([10], tokens: [1, 2]), "It changed its program, or its number was used again")
            XCTAssertNil(find([10], path: nil)?.programPath, "Held, but unnamed")
            XCTAssertNotNil(find([10], path: nil))
            XCTAssertNil(find([nil]))
        }

        /// Between finding the process and using the result of its signature check.
        func testAProcessReplacedBetweenTheChecksIsRefused() {
            let process = LocalControlProcess(pid: 10, token: Data([1]), programPath: "/a")
            func check(
                token: UInt8? = 1, holds: Bool = true, closesOnExec: Bool = true,
                signature: LocalControlSignature = LocalControlPeer.omniWM.signature
            ) -> LocalControlSignature? {
                var lookup = LocalControlLookup.finding { 10 }
                lookup.token = { _ in token.map { Data([$0]) } }
                lookup.socket = { _, _ in holds ? .init(closesOnExec: closesOnExec) : nil }
                lookup.signature = { $0 == Data([1]) ? signature : .unknown }
                return lookup.check(process, .example)?.signature
            }
            XCTAssertEqual(check(), LocalControlPeer.omniWM.signature)
            XCTAssertNil(check(token: 2), "Another program, or another process with the same number")
            XCTAssertNil(check(token: nil), "It ended")
            XCTAssertNil(check(holds: false))
            XCTAssertEqual(check(closesOnExec: false), .unidentified, "Opened before the program started")
            XCTAssertEqual(check(closesOnExec: false, signature: .unknown), .unknown)
            XCTAssertEqual(check(signature: .unidentified), .unidentified)
        }

        /// A server whose one client has the signature `signature` returns, and a PUT to send it.
        private func signedServer(
            displays: LocalControlDisplays, signature: @escaping @Sendable () -> LocalControlSignature,
            token: @escaping @Sendable () -> UInt8 = { 1 }
        ) async throws -> (server: LocalControlServer, put: URLRequest) {
            key = try fixture.approve("Signed")
            var lookup = LocalControlLookup.finding { 10 }
            lookup.signature = { _ in signature() }
            lookup.token = { _ in Data([token()]) }
            let server = LocalControlServer(access: fixture.access, displays: displays, port: 0, lookup: lookup)
            let port = try await listeningPort(of: server)
            var put = try authorized(XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays/\(uuid)")))
            put.httpMethod = "PUT"
            put.httpBody = Data(#"{"brightness": 42}"#.utf8)
            return (server, put)
        }

        private func status(of request: URLRequest) async throws -> Int? {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode
        }

        /// Over a real connection, so the checks also run where the server runs them.
        func testACopiedKeyIsRefusedOverHTTPAndTheApprovalStays() async throws {
            let displays = FakeDisplays()
            let current = OSAllocatedUnfairLock(initialState: LocalControlPeer.omniWM.signature)
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let (server, put) = try await signedServer(displays: displays, signature: {
                XCTAssertFalse(Thread.isMainThread)
                checks.withLock { $0 += 1 }
                return current.withLock { $0 }
            })
            defer { server.stop() }
            for (signature, expected) in [
                (LocalControlPeer.sameTeam.signature, 401), (.unidentified, 401), (.unknown, 503),
            ] {
                current.withLock { $0 = signature }
                let refused = try await status(of: put)
                XCTAssertEqual(refused, expected)
            }
            XCTAssertTrue(displays.writes.isEmpty)
            XCTAssertEqual(checks.withLock { $0 }, 3)
            var unknownKey = put
            unknownKey.setValue("Bearer \(key)0", forHTTPHeaderField: "Authorization")
            let refused = try await status(of: unknownKey)
            XCTAssertEqual(refused, 401)
            XCTAssertEqual(checks.withLock { $0 }, 3, "No signature check for a key that isn't one")

            current.withLock { $0 = LocalControlPeer.movedOmniWM.signature }
            let accepted = try await status(of: put)
            XCTAssertEqual(accepted, 200)
            XCTAssertEqual(displays.writes.count, 1)
            XCTAssertEqual(fixture.access.apps.map(\.name), ["Mullion", "Signed"])
        }

        /// The process changes its program while its signature is checked.
        func testAProcessReplacedDuringTheSignatureCheckGetsNoAnswer() async throws {
            let displays = FakeDisplays()
            let token = OSAllocatedUnfairLock<UInt8>(initialState: 1)
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let replaces = OSAllocatedUnfairLock(initialState: false)
            let (server, put) = try await signedServer(displays: displays, signature: {
                checks.withLock { $0 += 1 }
                if replaces.withLock({ $0 }) {
                    token.withLock { $0 = 2 }
                }
                return LocalControlPeer.omniWM.signature
            }, token: { token.withLock { $0 } })
            defer { server.stop() }
            let accepted = try await status(of: put)
            XCTAssertEqual(accepted, 200, "The same request works while the program stays")

            replaces.withLock { $0 = true }
            let url = try XCTUnwrap(put.url)
            let client = try await connect(to: UInt16(XCTUnwrap(url.port)))
            defer { client.cancel() }
            await send(
                "PUT \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(url.port ?? 0)\r\n"
                    + "Authorization: Bearer \(key)\r\nContent-Length: 17\r\n\r\n{\"brightness\":40}",
                on: client
            )
            let reply = await readToEnd(client)
            XCTAssertTrue(reply.isEmpty, "Closed without an answer")
            XCTAssertEqual(checks.withLock { $0 }, 2, "The signature was right; the check after it refused")
            XCTAssertEqual(token.withLock { $0 }, 2)
            XCTAssertEqual(displays.writes.count, 1)
            XCTAssertEqual(fixture.access.apps.map(\.name), ["Mullion", "Signed"])
        }

        func testRemovingAnAppDuringTheSignatureCheckCounts() async throws {
            let displays = FakeDisplays()
            let started = OSAllocatedUnfairLock(initialState: false)
            let gate = DispatchSemaphore(value: 0)
            let (server, put) = try await signedServer(displays: displays, signature: {
                started.withLock { $0 = true }
                gate.wait()
                return LocalControlPeer.omniWM.signature
            })
            defer { server.stop(); gate.signal() }
            let answer = Task { try await self.status(of: put) }
            try await waitUntil("the signature check") { started.withLock { $0 } }
            try fixture.access.remove(XCTUnwrap(fixture.access.app(forKey: key)).id)
            gate.signal()
            let refused = try await answer.value
            XCTAssertEqual(refused, 401)
            XCTAssertTrue(displays.writes.isEmpty)
        }

        /// The real lookup, on real connections of this process and of a command-line tool.
        func testFindsThisUsersProcessBehindALoopbackConnection() async throws {
            let (server, port) = try await startedServer(displays: FakeDisplays())
            defer { server.stop() }
            let client = try await connect(to: port)
            defer { client.cancel() }
            guard case let .hostPort(_, clientPort) = try XCTUnwrap(client.currentPath?.localEndpoint) else {
                return XCTFail("No local endpoint")
            }
            let address = try XCTUnwrap(LocalControlConnectionAddress(
                client: .hostPort(host: "127.0.0.1", port: clientPort), serverPort: port
            ))
            let process = try XCTUnwrap(LocalControlLookup.system.find(address))
            XCTAssertEqual(process.pid, getpid())
            XCTAssertEqual(process.programPath, Bundle.main.executablePath)
            XCTAssertNotNil(LocalControlLookup.system.check(process, address))
            XCTAssertEqual(
                LocalControlLookup.system.socket(getpid(), address), .init(closesOnExec: true),
                "Network.framework's sockets, like URLSession's, can't be handed on"
            )

            // Every part of the address counts.
            let loopback = address.clientAddress
            for wrong in [
                LocalControlConnectionAddress(
                    clientAddress: loopback, clientPort: clientPort.rawValue, serverAddress: loopback, serverPort: 1
                ),
                LocalControlConnectionAddress(
                    clientAddress: 1, clientPort: clientPort.rawValue, serverAddress: loopback, serverPort: port
                ),
                LocalControlConnectionAddress(
                    clientAddress: loopback, clientPort: clientPort.rawValue, serverAddress: 1, serverPort: port
                ),
            ] {
                XCTAssertNil(LocalControlLookup.system.find(wrong))
            }

            let curl = Process()
            curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            curl.arguments = ["-s", "-d", #"{"name":"Tool"}"#, "http://127.0.0.1:\(port)/v1/pairings"]
            curl.standardOutput = FileHandle.nullDevice
            try curl.run()
            try await waitUntil("curl's request") { fixture.prompt.asked.last == "Tool" }
            XCTAssertEqual(fixture.prompt.program, LocalControlProgram(path: "/usr/bin/curl"))
            XCTAssertEqual(fixture.prompt.protection, .keyOnly, "Signed by Apple, but anyone's tool")
        }

        // MARK: Real signatures

        /// A small program that opens `port` the way a plain C program does. Given a line on its
        /// input it changes to the program in its second argument. Without arguments it says that
        /// it runs, then sleeps.
        private func buildHelper(identifier: String, in folder: URL) throws -> URL {
            let source = folder.appendingPathComponent("\(identifier).c")
            let program = folder.appendingPathComponent(identifier)
            try Data("""
            #include <arpa/inet.h>
            #include <stdlib.h>
            #include <sys/socket.h>
            #include <unistd.h>
            int main(int count, char **arguments) {
                if (count > 2) {
                    struct sockaddr_in to = { .sin_family = AF_INET, .sin_port = htons(atoi(arguments[1])) };
                    to.sin_addr.s_addr = inet_addr("127.0.0.1");
                    char line;
                    if (connect(socket(AF_INET, SOCK_STREAM, 0), (void *)&to, sizeof to) || read(0, &line, 1) != 1)
                        return 1;
                    execl(arguments[2], arguments[2], NULL);
                    return 1;
                }
                write(1, "!", 1);
                for (;;) pause();
            }
            """.utf8).write(to: source)
            let built = try run("/usr/bin/xcrun", ["clang", source.path, "-o", program.path]) == 0
                && run("/usr/bin/codesign", ["-f", "-s", "-", "-o", "runtime", "-i", identifier, program.path]) == 0
            try XCTSkipUnless(built, "Can't build and sign a program here")
            return program
        }

        private func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }

        /// A copy signed without a developer, under an approved app's identifier, and the same
        /// process before and after it changes to another program with its connection open.
        func testAnAdHocCopyAndAReplacedProcessAreNotTheApprovedApp() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let copy = try buildHelper(identifier: "com.barut.OmniWM", in: folder)
            let other = try buildHelper(identifier: "com.example.other", in: folder)

            // Never reads the request, so the connection stays open.
            let (server, port) = try await startedServer(displays: FakeDisplays(), requestTimeout: 600)
            defer { server.stop() }
            let process = Process()
            let input = Pipe()
            process.executableURL = copy
            process.arguments = [String(port), other.path]
            process.standardInput = input
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            defer { process.terminate() }
            try await waitUntil("the connection") { server.connectionsForTesting.count == 1 }
            let address = try XCTUnwrap(LocalControlConnectionAddress(
                client: server.connectionsForTesting[0].endpoint, serverPort: port
            ))

            let system = LocalControlLookup.system
            let before = try XCTUnwrap(system.find(address))
            XCTAssertEqual(before.pid, process.processIdentifier)
            XCTAssertEqual(system.signature(before.token), .unidentified, "Ad hoc, whatever its identifier")
            XCTAssertEqual(system.check(before, address)?.signature, .unidentified)
            XCTAssertEqual(system.socket(before.pid, address), .init(closesOnExec: false))

            try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
            // The other program writes once it runs. If it never does, this ends with the process.
            let said = await Task.detached { output.fileHandleForReading.availableData }.value
            XCTAssertEqual(said, Data("!".utf8), "The other program runs")
            XCTAssertNotEqual(system.token(before.pid), before.token)
            XCTAssertNotNil(system.socket(before.pid, address), "The same process still has the connection")
            XCTAssertNil(system.check(before, address), "But it isn't the program that was found")
            XCTAssertEqual(system.signature(before.token), .unknown, "The old token stands for nothing now")
        }

        /// A program of an identified developer. A test can't make one, so this looks at what runs.
        func testKnowsASignedProgramByItsDeveloper() throws {
            let system = LocalControlLookup.system
            for pid in system.processes() {
                guard let token = system.token(pid), case let .signed(requirement) = system.signature(token),
                      let path = system.programPath(token)
                else { continue }
                // The file itself agrees.
                XCTAssertEqual(try run("/usr/bin/codesign", ["--verify", "-R=\(requirement)", path]), 0, path)
                XCTAssertNotEqual(requirement, LocalControlSignature.requirements(
                    identifier: "com.example.other", team: "AAAAAAAAAA"
                )[0])
                return
            }
            throw XCTSkip("No program with a developer identity is running here")
        }

        /// Prints what one request's lookups cost here. Not a limit, since CI machines vary.
        func testMeasuresTheLookups() async throws {
            let (server, port) = try await startedServer(displays: FakeDisplays(), requestTimeout: 600)
            defer { server.stop() }
            let client = try await connect(to: port)
            defer { client.cancel() }
            try await waitUntil("the connection") { server.connectionsForTesting.count == 1 }
            let address = try XCTUnwrap(LocalControlConnectionAddress(
                client: server.connectionsForTesting[0].endpoint, serverPort: port
            ))
            let process = try XCTUnwrap(LocalControlLookup.system.find(address))
            let clock = ContinuousClock()
            let find = clock.measure { for _ in 0 ..< 20 {
                _ = LocalControlLookup.system.find(address)
            } } / 20
            let check = clock.measure {
                for _ in 0 ..< 20 {
                    _ = LocalControlLookup.system.check(process, address)
                }
            } / 20
            print("Local Control lookups: find \(find), check \(check)")
        }

        // MARK: Quitting

        func testQuittingStopsLocalControlForGood() throws {
            let settings = AppSettings(defaults: fixture.defaults)
            settings.localControlEnabled = true
            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: 0)
            server.follow(settings)
            _ = try fixture.start("Other")
            server.shutDown()
            XCTAssertEqual(server.state, .stopped)
            XCTAssertFalse(fixture.prompt.isShowing)
            server.start()
            XCTAssertEqual(server.state, .stopped, "Nothing starts it again while Dimmerly quits")
            XCTAssertNotNil(fixture.access.app(forKey: key))
        }

        /// The delegate stops it before it decides whether quitting has to wait.
        func testTheAppDelegateStopsLocalControlWhenQuittingStarts() {
            let delegate = DimmerlyAppDelegate()
            XCTAssertIdentical(delegate.localControlServer, LocalControlServer.shared)
            // Its own server, because shutting down is for good.
            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: 0)
            delegate.localControlServer = server
            _ = delegate.applicationShouldTerminate(NSApp)
            XCTAssertTrue(server.isShutDown)
            XCTAssertFalse(LocalControlServer.shared.isShutDown)
        }
    }
#endif
