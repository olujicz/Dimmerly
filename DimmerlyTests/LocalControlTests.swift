//
//  LocalControlTests.swift
//  DimmerlyTests
//

#if !APPSTORE
    @testable import Dimmerly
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

    @MainActor
    final class LocalControlTests: XCTestCase {
        private let uuid = "3F443FF9-07FC-47CC-8AAA-EC03D66242E8"
        private let port: UInt16 = 47321

        private func request(
            _ method: String,
            _ path: String,
            headers: [String: String] = ["host": "127.0.0.1:47321"],
            body: String = ""
        ) -> LocalControlRequest {
            LocalControlRequest(method: method, path: path, headers: headers, body: Data(body.utf8))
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

        // MARK: Routes

        func testListsDisplays() throws {
            let response = LocalControlRouter.respond(
                to: request("GET", "/v1/displays"), port: port, displays: FakeDisplays()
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
                port: port, displays: displays
            )
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(try json(response)["brightness"] as? Int, 10, "Dimmerly's 10 % floor is reported back")
            XCTAssertEqual(displays.writes.first?.0, 5)
        }

        func testAcceptsLocalhostAndIgnoresAQueryString() {
            let response = LocalControlRouter.respond(
                to: request("GET", "/v1/displays?from=bar", headers: ["host": "localhost:47321"]),
                port: port, displays: FakeDisplays()
            )
            XCTAssertEqual(response.status, 200)
        }

        func testRefusesBrowserPagesAndForeignHosts() {
            let displays = FakeDisplays()
            let cases: [[String: String]] = [
                ["host": "127.0.0.1:47321", "origin": "https://example.com"],
                ["host": "127.0.0.1:47321", "origin": "null"],
                ["host": "evil.example:47321"],
                ["host": "127.0.0.1:8080"],
                [:],
            ]
            for headers in cases {
                let response = LocalControlRouter.respond(
                    to: request("PUT", "/v1/displays/\(uuid)", headers: headers, body: "{\"brightness\": 50}"),
                    port: port, displays: displays
                )
                XCTAssertEqual(response.status, 403, "\(headers)")
            }
            XCTAssertTrue(displays.writes.isEmpty)
        }

        func testRefusesBadBrightnessValues() {
            let bodies = ["", "{}", "{\"brightness\": 101}", "{\"brightness\": -1}", "{\"brightness\": \"50\"}", "[50]"]
            for body in bodies {
                let response = LocalControlRouter.respond(
                    to: request("PUT", "/v1/displays/\(uuid)", body: body), port: port, displays: FakeDisplays()
                )
                XCTAssertEqual(response.status, 400, body)
            }
        }

        func testAnswersUnknownDisplaysPathsAndMethods() {
            let displays = FakeDisplays()
            XCTAssertEqual(LocalControlRouter.respond(
                to: request("PUT", "/v1/displays/NOPE", body: "{\"brightness\": 50}"), port: port, displays: displays
            ).status, 404)
            func status(_ method: String, _ path: String) -> Int {
                LocalControlRouter.respond(to: request(method, path), port: port, displays: displays).status
            }
            XCTAssertEqual(status("GET", "/v2/displays"), 404)
            XCTAssertEqual(status("DELETE", "/v1/displays"), 405)
            XCTAssertEqual(status("GET", "/v1/displays/\(uuid)"), 405)
        }

        // MARK: Server

        func testServesRequestsOnLoopbackWhileOn() async throws {
            let server = LocalControlServer(displays: FakeDisplays(), port: 0)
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

            let server = LocalControlServer(displays: FakeDisplays(), port: 0)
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
    }
#endif
