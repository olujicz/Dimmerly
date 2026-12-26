//
//  LocalControlBurstTests.swift
//  DimmerlyTests
//
//  Local Control under load: who gets room when connections arrive in bursts, the key that
//  can be collected again after a lost answer, and a quick off and on, through a real listener.
//

#if !APPSTORE
    import Darwin
    @testable import Dimmerly
    import Network
    import os
    import XCTest

    @MainActor
    final class LocalControlBurstTests: XCTestCase {
        private let uuid = "3F443FF9-07FC-47CC-8AAA-EC03D66242E8"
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

        private func authorized(_ url: URL) -> URLRequest {
            var request = URLRequest(url: url)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            return request
        }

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

        private func connect(to port: UInt16) async throws -> NWConnection {
            let client = try NWConnection(
                host: "127.0.0.1", port: XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp
            )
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

        /// Opens `count` connections with plain sockets, one straight after the other. Each one is in the
        /// listener's queue when its `connect` returns. `NWConnection` clients are no good for a burst:
        /// 300 of them need seconds to get going, longer on a busy machine, before the first connects.
        private func openBurst(of count: Int, to port: UInt16) throws -> [Int32] {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let sockets = (0 ..< count).map { _ in socket(AF_INET, SOCK_STREAM, 0) }
            guard !sockets.contains(-1) else {
                sockets.filter { $0 >= 0 }.forEach { close($0) }
                throw POSIXError(.EMFILE)
            }
            for client in sockets {
                // The server may already have turned it away, so the result says nothing.
                _ = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            return sockets
        }

        private func rawClient(to port: UInt16) throws -> NWConnection {
            let client = try NWConnection(
                host: "127.0.0.1", port: XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp
            )
            client.start(queue: .global())
            return client
        }

        private nonisolated static func fetch(_ request: URLRequest, using session: URLSession = .shared) async throws
            -> Int
        {
            let (_, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }

        private func httpStatus(of request: URLRequest) async throws -> Int {
            try await Self.fetch(request)
        }

        // MARK: Off and straight back on

        /// A port that was free a moment ago. A closed socket gives it up at once, unlike a listener.
        private func freePort() throws -> UInt16 {
            let probe = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(probe) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(probe, $0, length) == 0 && getsockname(probe, $0, &length) == 0
                }
            }
            guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
            return UInt16(bigEndian: address.sin_port)
        }

        /// Cancelling a listener takes a moment to free its port, so a start that follows at once
        /// must wait for that instead of finding the port taken.
        func testRestartsOnItsPortRightAfterStopping() async throws {
            let port = try freePort()
            let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: port)
            defer { server.stop() }
            _ = try await listeningPort(of: server)

            for round in 1 ... 60 {
                // An open connection is what makes the old listener slow enough to be caught.
                let client = try await connect(to: port)
                defer { client.cancel() }
                try await waitUntil("the connection to take a slot") { server.slotCountsForTesting != (0, 0) }
                server.stop()
                server.start()
                try await waitUntil("round \(round) to settle") { server.state != .starting }
                guard server.state == .listening(port: port) else {
                    return XCTFail("Round \(round) ended \(server.state)")
                }
            }
        }

        func testAStopOrQuitWhileARestartWaitsKeepsTheServerOff() async throws {
            for quits in [false, true] {
                let server = LocalControlServer(access: fixture.access, displays: FakeDisplays(), port: 0)
                _ = try await listeningPort(of: server)
                server.stop()
                server.start()
                if quits {
                    server.shutDown()
                } else {
                    server.stop()
                }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(server.state, .stopped)
                XCTAssertNil(server.listenerForTesting)
            }
        }

        func testAdmissionKeepsTheKindsOfRoomApart() {
            let admission = LocalControlAdmission(
                maximumUnverified: 2, maximumVerified: 4, maximumUnapproved: 2, maximumPerProgram: 3
            )
            let ids = (0 ..< 10).map { _ in NWConnection(host: "127.0.0.1", port: 9, using: .tcp) }
                .map(ObjectIdentifier.init)
            XCTAssertTrue(admission.admit(ids[0]))
            XCTAssertTrue(admission.admit(ids[1]))
            XCTAssertTrue(admission.admit(ids[1]), "Asking again takes no second room")
            XCTAssertFalse(admission.admit(ids[2]), "Unverified room is full")
            XCTAssertTrue(admission.verify(ids[0], program: "a", approved: false))
            XCTAssertTrue(admission.admit(ids[2]), "A verified connection no longer uses unverified room")
            XCTAssertTrue(admission.verify(ids[1], program: "b", approved: false))
            XCTAssertFalse(admission.verify(ids[2], program: "c", approved: false), "No approval: two")
            XCTAssertEqual(admission.counts.unverified, 0, "The failed one gave its room up")
            XCTAssertFalse(admission.verify(ids[2], program: "d", approved: true), "and is gone")
            XCTAssertTrue(admission.admit(ids[3]))
            XCTAssertTrue(admission.verify(ids[3], program: "e", approved: true), "Room is kept for approved ones")
            XCTAssertTrue(admission.admit(ids[4]))
            XCTAssertTrue(admission.verify(ids[4], program: "e", approved: true))
            XCTAssertTrue(admission.admit(ids[5]))
            XCTAssertFalse(admission.verify(ids[5], program: "f", approved: true), "Verified room is full")
            admission.release(ids[3])
            admission.release(ids[3])
            XCTAssertEqual(admission.counts.verified, 3, "Releasing twice gives back once")
            admission.releaseAll()
            XCTAssertEqual(admission.counts.verified + admission.counts.unverified, 0)

            for index in 6 ..< 9 {
                XCTAssertTrue(admission.admit(ids[index]))
                XCTAssertTrue(admission.verify(ids[index], program: "g", approved: true))
            }
            XCTAssertTrue(admission.admit(ids[9]))
            XCTAssertFalse(admission.verify(ids[9], program: "g", approved: true), "One program has three")
        }

        func testACallbackOfAnOldListenerTakesNoRoom() {
            let admission = LocalControlAdmission(
                maximumUnverified: 4, maximumVerified: 4, maximumUnapproved: 4, maximumPerProgram: 4
            )
            let old = admission.generation
            let first = ObjectIdentifier(NWConnection(host: "127.0.0.1", port: 9, using: .tcp))
            XCTAssertTrue(admission.admit(first, generation: old))
            admission.retire()
            XCTAssertEqual(admission.counts.unverified, 0)
            let late = ObjectIdentifier(NWConnection(host: "127.0.0.1", port: 9, using: .tcp))
            XCTAssertFalse(admission.admit(late, generation: old), "Late, from the old listener")
            XCTAssertEqual(admission.counts.unverified, 0)
            XCTAssertTrue(admission.admit(late, generation: admission.generation))
        }

        /// A burst arrives on the listener's own queue, as it does in use, and each connection past
        /// the waiting places is turned away there. The server answers once the lookups are done.
        func testABurstOnTheRealListenerKeepsToItsPlacesAndTheServerAnswersAfter() async throws {
            let gate = DispatchSemaphore(value: 0)
            let program = OSAllocatedUnfairLock(initialState: "/usr/bin/curl")
            let other = LocalControlPeer(programPath: "/opt/other/tool", signature: .unidentified)
            _ = try fixture.approve("Other", from: other)
            let lookup = LocalControlLookup(
                processes: { gate.wait(); return [10] },
                socket: { _, _ in .init(closesOnExec: true) },
                token: { _ in Data([1]) },
                programPath: { _ in program.withLock { $0 } },
                signature: { _ in .unidentified }
            )
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600, lookup: lookup
            )
            let waiting = LocalControlServer.maximumUnverifiedConnections
            // More than every lookup that could be waiting, so none is left blocked.
            defer { server.stop(); for _ in 0 ..< 2 * waiting {
                gate.signal()
            } }
            let port = try await listeningPort(of: server)
            let clients = try openBurst(of: 300, to: port)
            defer { clients.forEach { close($0) } }
            try await waitUntil("the waiting places to fill") { server.slotCountsForTesting.unverified == waiting }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(server.slotCountsForTesting.unverified, waiting, "Never more")
            XCTAssertEqual(server.openConnectionCount, waiting)

            // The burst's lookups finish, those of connections the listener hands over later too. Its
            // program may keep its share, no more.
            for _ in 0 ..< clients.count {
                gate.signal()
            }
            let share = LocalControlServer.maximumConnectionsPerProgram
            try await waitUntil("the burst to be cut to its program's share") {
                server.openConnectionCount == share && server.slotCountsForTesting.verified == share
            }
            program.withLock { $0 = "/opt/other/tool" }
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays"))
            let request = authorized(url)
            async let answer = Self.fetch(request)
            gate.signal()
            let code = try await answer
            XCTAssertEqual(code, 200)
        }

        /// While other connections hold every waiting place but one, an approved app's request is
        /// looked up in its turn and answered.
        func testAnApprovedRequestIsAnsweredWhileTheWaitingPlacesAreUnderPressure() async throws {
            let gate = DispatchSemaphore(value: 0)
            let started = OSAllocatedUnfairLock(initialState: 0)
            let waiting = LocalControlServer.maximumUnverifiedConnections
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600,
                lookup: .finding {
                    let number = started.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    // Another account's connections: slow to be told apart, and found to be foreign.
                    guard number >= waiting else {
                        gate.wait()
                        return nil
                    }
                    return 10
                }
            )
            defer { server.stop(); for _ in 0 ..< waiting {
                gate.signal()
            } }
            let port = try await listeningPort(of: server)
            let others = try (0 ..< waiting - 1).map { _ in try rawClient(to: port) }
            defer { others.forEach { $0.cancel() } }
            try await waitUntil("the other connections") { server.slotCountsForTesting.unverified == waiting - 1 }

            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays"))
            let request = authorized(url)
            async let answer = Self.fetch(request)
            try await waitUntil("the app's connection") { server.slotCountsForTesting.unverified == waiting }
            for _ in 0 ..< waiting - 1 {
                gate.signal()
            }
            let code = try await answer
            XCTAssertEqual(code, 200)
        }

        /// One program, however many connections it opens, leaves the other programs their room;
        /// and programs with no approval can't take what is kept for approved ones.
        func testProgramsWithNoApprovalCannotTakeTheRoomKeptForAnApprovedApp() async throws {
            let flood = LocalControlServer.maximumUnapprovedConnections + 4
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600,
                // Each connection of the flood is another program with no approval; then the approved one.
                lookup: .programs { $0 <= flood ? "/tmp/flood\($0)" : "/usr/bin/curl" }
            )
            defer { server.stop() }
            let port = try await listeningPort(of: server)
            var clients: [NWConnection] = []
            defer { clients.forEach { $0.cancel() } }
            for opened in 1 ... flood {
                try await clients.append(connect(to: port))
                try await waitUntil("lookup \(opened)") { server.slotCountsForTesting.unverified == 0 }
            }
            let share = LocalControlServer.maximumUnapprovedConnections
            try await waitUntil("the flood to be cut to its share") {
                server.openConnectionCount == share && server.slotCountsForTesting.verified == share
            }

            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays"))
            let code = try await httpStatus(of: authorized(url))
            XCTAssertEqual(code, 200, "The approved app gets through")
        }

        /// OmniWM, which runs Mullion, has six connections open at once, plus a poll.
        func testSixParallelWritesAndAPollAreAllAnswered() async throws {
            let gate = DispatchSemaphore(value: 0)
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600,
                lookup: .finding { gate.wait(); return 10 }
            )
            defer { server.stop(); for _ in 0 ..< 7 {
                gate.signal()
            } }
            let port = try await listeningPort(of: server)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpMaximumConnectionsPerHost = 8
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            var requests = try (0 ..< 6).map { index -> URLRequest in
                var put = try authorized(XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays/\(uuid)")))
                put.httpMethod = "PUT"
                put.httpBody = Data("{\"brightness\":\(40 + index)}".utf8)
                return put
            }
            try requests.append(authorized(XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays"))))
            let tasks = requests.map { request in
                Task { try await Self.fetch(request, using: session) }
            }
            try await waitUntil("seven connections") { server.slotCountsForTesting.unverified == 7 }
            for _ in 0 ..< 7 {
                gate.signal()
            }
            var codes: [Int] = []
            for task in tasks {
                try await codes.append(task.value)
            }
            XCTAssertEqual(codes, Array(repeating: 200, count: 7))
        }

        /// The answer that carried the key is lost; the same process asks again and gets the key.
        func testALostKeyAnswerIsRecoveredByTheSameProcessThroughTheListener() async throws {
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600,
                lookup: .finding { 10 }
            )
            defer { server.stop() }
            let port = try await listeningPort(of: server)
            var post = try URLRequest(url: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/pairings")))
            post.httpMethod = "POST"
            post.httpBody = Data(#"{"name": "Second"}"#.utf8)
            let (created, _) = try await URLSession.shared.data(for: post)
            let id = try XCTUnwrap(
                (JSONSerialization.jsonObject(with: created) as? [String: Any])?["id"] as? String
            )
            try XCTUnwrap(fixture.prompt.decide)(true)

            // Asks for the key, and goes away without reading the answer.
            let client = try rawClient(to: port)
            defer { client.cancel() }
            await send("GET /v1/pairings/\(id) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n", on: client)
            client.cancel()
            try await waitUntil("the key to be handed out") { fixture.reloaded().apps.count == 2 }

            let (data, response) = try await URLSession.shared.data(
                from: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/pairings/\(id)"))
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let again = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let recovered = try XCTUnwrap(again["key"] as? String)
            XCTAssertEqual(fixture.access.apps.count, 2, "No second approval")
            XCTAssertNotNil(fixture.access.app(forKey: recovered))
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays"))
            var list = URLRequest(url: url)
            list.setValue("Bearer \(recovered)", forHTTPHeaderField: "Authorization")
            let code = try await httpStatus(of: list)
            XCTAssertEqual(code, 200, "The key works")
        }

        // MARK: Who holds the connection

        private func fakeLookup(
            list: @escaping @Sendable () -> [pid_t]? = { [10, 11, 12] },
            holding: @escaping @Sendable (pid_t) -> LocalControlLookup.Holding
        ) -> LocalControlLookup {
            LocalControlLookup(
                processes: { [10, 11, 12] },
                socket: { pid, _ in pid == 10 ? .init(closesOnExec: true) : nil },
                token: { _ in Data([1]) },
                programPath: { _ in "/usr/bin/curl" },
                signature: { _ in .unidentified },
                allProcesses: list,
                holding: { pid, _ in holding(pid) }
            )
        }

        func testASoleHolderNeedsEveryOtherProcessToBeReadable() {
            let process = LocalControlProcess(pid: 10, token: Data([1]), programPath: "/usr/bin/curl")
            let address = LocalControlConnectionAddress(
                clientAddress: 1, clientPort: 2, serverAddress: 1, serverPort: 3
            )
            func exclusive(_ lookup: LocalControlLookup, checking: Bool = true) -> Bool? {
                lookup.check(process, address, checkingHolders: checking)?.exclusiveSocket
            }
            XCTAssertEqual(exclusive(fakeLookup { _ in .doesNotHold }), true)
            XCTAssertNil(exclusive(fakeLookup { $0 == 11 ? .unreadable : .doesNotHold }), "Unknown, not alone")
            XCTAssertEqual(exclusive(fakeLookup { $0 == 12 ? .holds : .doesNotHold }), false)
            XCTAssertEqual(exclusive(fakeLookup { $0 == 11 ? .unreadable : .holds }), false, "A holder is found")
            XCTAssertNil(exclusive(fakeLookup(list: { nil }, holding: { _ in .doesNotHold })), "No list")
            XCTAssertNil(exclusive(fakeLookup(list: { [11, 12] }, holding: { _ in .doesNotHold })), "Not itself")
            XCTAssertNil(exclusive(fakeLookup { _ in .holds }, checking: false), "Not asked, not looked")
        }

        /// Polls and the first collection don't search the user's processes. A second hand-out does,
        /// and gets the key only when every other process could be read.
        func testOnlyASecondHandOutSearchesForOtherHolders() async throws {
            let scans = OSAllocatedUnfairLock(initialState: 0)
            let other = OSAllocatedUnfairLock(initialState: LocalControlLookup.Holding.unreadable)
            let isSlow = OSAllocatedUnfairLock(initialState: false)
            let gate = DispatchSemaphore(value: 0)
            let lookup = LocalControlLookup(
                processes: { [10, 11] },
                socket: { pid, _ in pid == 10 ? .init(closesOnExec: true) : nil },
                token: { _ in Data([1]) },
                programPath: { _ in "/usr/bin/curl" },
                signature: { _ in .unidentified },
                allProcesses: {
                    XCTAssertFalse(Thread.isMainThread)
                    scans.withLock { $0 += 1 }
                    if isSlow.withLock({ $0 }) {
                        XCTAssertEqual(gate.wait(timeout: .now() + 5), .success, "Other requests waited for it")
                    }
                    return [10, 11]
                },
                holding: { _, _ in other.withLock { $0 } }
            )
            let server = LocalControlServer(
                access: fixture.access, displays: FakeDisplays(), port: 0, requestTimeout: 600, lookup: lookup
            )
            defer { server.stop() }
            let port = try await listeningPort(of: server)
            var post = try URLRequest(url: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/pairings")))
            post.httpMethod = "POST"
            post.httpBody = Data(#"{"name": "Second"}"#.utf8)
            let (created, _) = try await URLSession.shared.data(for: post)
            let id = try XCTUnwrap((JSONSerialization.jsonObject(with: created) as? [String: Any])?["id"] as? String)
            let poll = try URLRequest(url: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/pairings/\(id)")))
            let waiting = try await Self.fetch(poll)
            XCTAssertEqual(waiting, 200)
            try XCTUnwrap(fixture.prompt.decide)(true)
            let first = try await Self.fetch(poll)
            XCTAssertEqual(first, 200, "The first collection doesn't depend on the search")
            XCTAssertEqual(scans.withLock { $0 }, 0, "No search for a poll or the first collection")

            let unknown = try await Self.fetch(poll)
            XCTAssertEqual(unknown, 503, "Another process couldn't be read")
            XCTAssertEqual(scans.withLock { $0 }, 1)
            other.withLock { $0 = .holds }
            let shared = try await Self.fetch(poll)
            XCTAssertEqual(shared, 404, "Another process holds the connection")
            other.withLock { $0 = .doesNotHold }
            let recovered = try await Self.fetch(poll)
            XCTAssertEqual(recovered, 200, "This process alone holds it")
            XCTAssertEqual(scans.withLock { $0 }, 3)

            isSlow.withLock { $0 = true }
            async let slow = Self.fetch(poll)
            try await waitUntil("the slow search") { scans.withLock { $0 } == 4 }
            let list = try authorized(XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/displays")))
            let meanwhile = try await httpStatus(of: list)
            XCTAssertEqual(meanwhile, 200)
            gate.signal()
            let late = try await slow
            XCTAssertEqual(late, 200)
        }

        /// The real system lookup, on a loopback connection this process holds: alone, also while an
        /// ended process is still listed, then with a second process that holds the same socket.
        func testTheSystemLookupSeesASecondHolderOfARealSocket() async throws {
            let listener = socket(AF_INET, SOCK_STREAM, 0)
            let client = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(listener); close(client) }
            var bound = sockaddr_in()
            bound.sin_family = sa_family_t(AF_INET)
            bound.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
            let size = socklen_t(MemoryLayout<sockaddr_in>.size)
            func call(
                _ fd: Int32, _ address: inout sockaddr_in, _ body: (Int32, UnsafeMutablePointer<sockaddr>) -> Int32
            ) -> Int32 {
                withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body(fd, $0) }
                }
            }
            XCTAssertEqual(call(listener, &bound) { Darwin.bind($0, $1, size) }, 0)
            XCTAssertEqual(listen(listener, 1), 0)
            var length = size
            XCTAssertEqual(call(listener, &bound) { getsockname($0, $1, &length) }, 0)
            XCTAssertEqual(call(client, &bound) { Darwin.connect($0, $1, size) }, 0)
            var mine = sockaddr_in()
            length = size
            XCTAssertEqual(call(client, &mine) { getsockname($0, $1, &length) }, 0)
            let address = LocalControlConnectionAddress(
                clientAddress: mine.sin_addr.s_addr, clientPort: UInt16(bigEndian: mine.sin_port),
                serverAddress: bound.sin_addr.s_addr, serverPort: UInt16(bigEndian: bound.sin_port)
            )

            let system = LocalControlLookup.system
            let process = try XCTUnwrap(system.find(address))
            XCTAssertEqual(process.pid, getpid())
            XCTAssertEqual(system.check(process, address, checkingHolders: true)?.exclusiveSocket, true, "Alone")

            func start(_ program: String, _ argument: String? = nil, passingOn file: Int32? = nil) throws -> pid_t {
                var actions: posix_spawn_file_actions_t?
                posix_spawn_file_actions_init(&actions)
                defer { posix_spawn_file_actions_destroy(&actions) }
                if let file {
                    posix_spawn_file_actions_adddup2(&actions, file, 9)
                }
                var arguments = [strdup(program), argument.flatMap { strdup($0) }, nil]
                defer { arguments.forEach { free($0) } }
                var child: pid_t = 0
                try XCTSkipUnless(posix_spawn(&child, program, &actions, nil, &arguments, environ) == 0)
                return child
            }
            func end(_ child: pid_t) {
                kill(child, SIGKILL)
                waitpid(child, nil, 0)
            }

            // Ended, but listed until this process asks for its status.
            let ended = try start("/usr/bin/true")
            defer { end(ended) }
            var status = siginfo_t()
            XCTAssertEqual(waitid(P_PID, id_t(ended), &status, WEXITED | WNOWAIT), 0)
            XCTAssertEqual(system.allProcesses()?.contains(ended), true, "Still listed")
            XCTAssertEqual(system.check(process, address, checkingHolders: true)?.exclusiveSocket, true, "Ended")

            let child = try start("/bin/sleep", "60", passingOn: client)
            defer { end(child) }
            for _ in 0 ..< 300 where system.socket(child, address) == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(system.socket(child, address), "The second process holds the socket")
            XCTAssertEqual(
                system.check(process, address, checkingHolders: true)?.exclusiveSocket, false, "Two holders"
            )
        }
    }
#endif
