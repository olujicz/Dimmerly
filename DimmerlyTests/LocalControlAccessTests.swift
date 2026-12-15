//
//  LocalControlAccessTests.swift
//  DimmerlyTests
//

#if !APPSTORE
    import AppKit
    @testable import Dimmerly
    import XCTest

    extension LocalControlPeer {
        static let omniWM = LocalControlPeer(programPath: "/Applications/OmniWM.app/Contents/MacOS/OmniWM")
    }

    /// Records the questions asked and lets a test answer the one that is showing.
    @MainActor
    final class FakeLocalControlPrompt: LocalControlPrompting {
        private(set) var asked: [String] = []
        private(set) var program: LocalControlProgram?
        private(set) var decide: (@MainActor (Bool) -> Void)?

        var isShowing: Bool {
            decide != nil
        }

        func show(appName: String, program: LocalControlProgram?, decide: @escaping @MainActor (Bool) -> Void) {
            asked.append(appName)
            self.program = program
            self.decide = decide
        }

        func dismiss() {
            decide = nil
        }
    }

    /// Access backed by defaults of its own, with a fake prompt and a clock the test moves.
    @MainActor
    final class LocalControlAccessFixture {
        let suite = "LocalControlTests-\(UUID().uuidString)"
        let defaults: UserDefaults
        let prompt = FakeLocalControlPrompt()
        private(set) var access: LocalControlAccess
        private final class Clock {
            var time = ContinuousClock.now
        }

        private let clock = Clock()

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            access = LocalControlAccess(defaults: defaults, prompt: prompt, now: { [clock] in clock.time })
        }

        func advance(_ seconds: Int) {
            clock.time += .seconds(seconds)
        }

        /// What a relaunch would load.
        func reloaded() -> LocalControlAccess {
            LocalControlAccess(defaults: defaults, prompt: FakeLocalControlPrompt())
        }

        func start(_ name: String = "Mullion") throws -> String {
            guard case let .created(id, _) = access.request(name: name, from: .omniWM) else {
                throw CocoaError(.featureUnsupported)
            }
            return id
        }

        /// Approves an app as the user would and returns its key.
        func approve(_ name: String = "Mullion") throws -> String {
            let id = try start(name)
            try XCTUnwrap(prompt.decide)(true)
            guard case let .approved(key) = access.status(ofRequest: id) else {
                throw CocoaError(.featureUnsupported)
            }
            return key
        }

        func cleanUp() {
            access.cancelRequests()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @MainActor
    final class LocalControlAccessTests: XCTestCase {
        private var fixture: LocalControlAccessFixture!
        private var access: LocalControlAccess {
            fixture.access
        }

        private var prompt: FakeLocalControlPrompt {
            fixture.prompt
        }

        override func setUp() async throws {
            fixture = try LocalControlAccessFixture()
        }

        override func tearDown() async throws {
            fixture.cleanUp()
            fixture = nil
        }

        private func answer(_ allowed: Bool) throws {
            try XCTUnwrap(prompt.decide)(allowed)
        }

        // MARK: Contract

        private func respond(
            _ method: String, _ path: String, body: String = "", headers: [String: String] = [:]
        ) -> (status: Int, body: String) {
            let response = LocalControlRouter.respond(
                to: LocalControlRequest(
                    method: method, path: path,
                    headers: ["host": "127.0.0.1:47321"].merging(headers) { $1 },
                    body: Data(body.utf8)
                ),
                port: 47321, displays: NoDisplays(), access: access, peer: .omniWM
            )
            return (response.status, String(data: response.body, encoding: .utf8) ?? "")
        }

        /// The exact answers described on `LocalControlRouter`.
        func testAnswersAsTheContractSays() throws {
            let created = respond("POST", "/v1/pairings", body: #"{"name": "Mullion"}"#)
            XCTAssertEqual(created.status, 201)
            let fields = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(created.body.utf8)) as? [String: Any]
            )
            let id = try XCTUnwrap(fields["id"] as? String)
            XCTAssertNotNil(id.wholeMatch(of: /[0-9a-f]{64}/))
            XCTAssertEqual(created.body, #"{"expiresIn":120,"id":"\#(id)","status":"pending"}"#)

            fixture.advance(2)
            let waiting = respond("GET", "/v1/pairings/\(id)")
            XCTAssertEqual(waiting.status, 200)
            XCTAssertEqual(waiting.body, #"{"expiresIn":118,"status":"pending"}"#)

            let second = respond("POST", "/v1/pairings", body: #"{"name": "Other"}"#)
            XCTAssertEqual(second.status, 409)
            XCTAssertEqual(second.body, #"{"error":"pairing_in_progress","retryAfter":118}"#)

            try answer(true)
            let approved = respond("GET", "/v1/pairings/\(id)")
            XCTAssertEqual(approved.status, 200)
            let match = try XCTUnwrap(
                approved.body.wholeMatch(of: /\{"key":"([0-9a-f]{64})","status":"approved"\}/)
            )
            let key = String(match.1)
            let again = respond("GET", "/v1/pairings/\(id)")
            XCTAssertEqual(again.status, 404, "The key is sent once")
            XCTAssertEqual(again.body, #"{"error":"unknown_pairing"}"#)

            let list = respond("GET", "/v1/displays", headers: ["authorization": "Bearer \(key)"])
            XCTAssertEqual(list.status, 200)
            XCTAssertEqual(list.body, #"{"displays":[],"version":1}"#)
            let refused = respond("GET", "/v1/displays")
            XCTAssertEqual(refused.status, 401)
            XCTAssertEqual(refused.body, #"{"error":"unauthorized"}"#)
        }

        func testReportsDeniedPausedAndExpired() throws {
            let first = try fixture.start()
            try answer(false)
            let denied = respond("GET", "/v1/pairings/\(first)")
            XCTAssertEqual(denied.status, 200)
            XCTAssertEqual(denied.body, #"{"status":"denied"}"#)
            let paused = respond("POST", "/v1/pairings", body: #"{"name": "Mullion"}"#)
            XCTAssertEqual(paused.status, 429)
            XCTAssertEqual(paused.body, #"{"error":"pairing_paused","retryAfter":60}"#)

            fixture.advance(60)
            let second = try fixture.start()
            fixture.advance(120)
            let expired = respond("GET", "/v1/pairings/\(second)")
            XCTAssertEqual(expired.status, 200)
            XCTAssertEqual(expired.body, #"{"status":"expired"}"#)
            fixture.advance(300)
            XCTAssertEqual(respond("GET", "/v1/pairings/\(second)").status, 404)
        }

        func testRefusesBadPairingRequests() {
            for body in ["", "{}", #"{"name": 5}"#, #"{"name": ""}"#, #"{"name": " \u200b\u202e "}"#] {
                let reply = respond("POST", "/v1/pairings", body: body)
                XCTAssertEqual(reply.status, 400, body)
                XCTAssertEqual(reply.body, #"{"error":"invalid_name"}"#)
            }
            XCTAssertEqual(respond("GET", "/v1/pairings").status, 405)
            XCTAssertEqual(respond("POST", "/v1/pairings/x").status, 405)
            XCTAssertEqual(respond("GET", "/v1/pairings/x").status, 404)
            XCTAssertTrue(prompt.asked.isEmpty)
        }

        func testTheBrowserAndHostChecksCoverPairing() {
            for headers in [["origin": "https://example.com"], ["sec-fetch-site": "none"], ["host": "evil.example"]] {
                let reply = respond("POST", "/v1/pairings", body: #"{"name": "Mullion"}"#, headers: headers)
                XCTAssertEqual(reply.status, 403, "\(headers)")
            }
            XCTAssertTrue(prompt.asked.isEmpty)
        }

        // MARK: Keys

        func testOnlyAHashOfTheKeyIsSaved() throws {
            let key = try fixture.approve()
            let saved = try XCTUnwrap(fixture.defaults.data(forKey: LocalControlAccess.defaultsKey))
            XCTAssertFalse(String(data: saved, encoding: .utf8)?.contains(key) ?? true)
            let relaunched = fixture.reloaded()
            XCTAssertEqual(relaunched.app(forKey: key)?.name, "Mullion", "Still approved after a relaunch")
            XCTAssertNil(relaunched.app(forKey: LocalControlAccess.hash(key).base64EncodedString()))
        }

        func testKeysDifferAndOnlyTheWholeKeyWorks() throws {
            let first = try fixture.approve("One")
            let second = try fixture.approve("Two")
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(access.app(forKey: first)?.name, "One")
            XCTAssertEqual(access.app(forKey: second)?.name, "Two")
            for wrong in ["", String(first.dropLast()), first + "0", first.uppercased() + "x"] {
                XCTAssertNil(access.app(forKey: wrong))
            }
        }

        func testTellsEqualHashesFromDifferentOnes() {
            let bytes = Data([1, 2, 3])
            XCTAssertTrue(LocalControlAccess.constantTimeEqual(bytes, Data([1, 2, 3])))
            XCTAssertFalse(LocalControlAccess.constantTimeEqual(bytes, Data([9, 2, 3])))
            XCTAssertFalse(LocalControlAccess.constantTimeEqual(bytes, Data([1, 2, 9])))
            XCTAssertFalse(LocalControlAccess.constantTimeEqual(bytes, Data([1, 2])))
        }

        func testRemovingAnAppEndsItsAccessAndIsSaved() throws {
            let key = try fixture.approve("One")
            let kept = try fixture.approve("Two")
            let app = try XCTUnwrap(access.app(forKey: key))
            access.remove(app.id)
            XCTAssertNil(access.app(forKey: key))
            XCTAssertNotNil(access.app(forKey: kept))
            XCTAssertEqual(fixture.reloaded().apps.map(\.name), ["Two"])
        }

        // MARK: Requests

        func testAnUncollectedApprovalCanBeRemovedAndRunsOut() throws {
            let first = try fixture.start()
            try answer(true)
            XCTAssertEqual(access.apps.count, 1, "Listed at once")
            XCTAssertTrue(fixture.reloaded().apps.isEmpty, "Saved only once the app has its key")
            access.remove(access.apps[0].id)
            XCTAssertNil(access.status(ofRequest: first), "Removed before it collected the key")

            let second = try fixture.start()
            try answer(true)
            fixture.advance(300)
            XCTAssertNil(access.status(ofRequest: second))
            XCTAssertTrue(access.apps.isEmpty)
        }

        func testALateAnswerApprovesNothing() throws {
            let id = try fixture.start()
            let late = try XCTUnwrap(prompt.decide)
            fixture.advance(120)
            late(true)
            XCTAssertEqual(access.status(ofRequest: id), .expired)
            XCTAssertFalse(prompt.isShowing, "The prompt closes with the request")
            XCTAssertTrue(access.apps.isEmpty)
        }

        func testAnAnswerToAnEarlierPromptDoesNotCountForTheNext() throws {
            _ = try fixture.start("First")
            let earlier = try XCTUnwrap(prompt.decide)
            access.cancelRequests()
            let second = try fixture.start("Second")
            earlier(true)
            XCTAssertEqual(access.status(ofRequest: second), .pending(expiresIn: 120))
            XCTAssertTrue(access.apps.isEmpty)
        }

        func testThePauseDoublesUpToAnHourAndEndsWithAnApproval() throws {
            var pauses: [Int] = []
            for round in 0 ..< 8 {
                _ = try fixture.start()
                if round.isMultiple(of: 2) {
                    try answer(false)
                } else {
                    fixture.advance(120) // left unanswered
                }
                guard case let .paused(seconds) = access.request(name: "Again", from: .omniWM) else {
                    return XCTFail("Not paused in round \(round)")
                }
                pauses.append(seconds)
                fixture.advance(seconds)
            }
            XCTAssertEqual(pauses, [60, 120, 240, 480, 960, 1920, 3600, 3600])
            XCTAssertEqual(prompt.asked.count, 8, "Refused requests show nothing")

            _ = try fixture.approve()
            _ = try fixture.start()
            try answer(false)
            let again = access.request(name: "Again", from: .omniWM)
            XCTAssertEqual(again, .paused(retryAfter: 60), "Back to the first pause")
        }

        func testAnUnansweredPromptClosesWithoutAnyRequest() async throws {
            let prompt = FakeLocalControlPrompt()
            let access = LocalControlAccess(
                defaults: fixture.defaults, prompt: prompt, answerTime: .milliseconds(50)
            )
            _ = access.request(name: "Mullion", from: .omniWM)
            for _ in 0 ..< 500 where prompt.isShowing {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(prompt.isShowing)
        }

        // MARK: Names

        func testCleansNames() {
            XCTAssertEqual(LocalControlAppName.cleaned("Mullion"), "Mullion")
            XCTAssertEqual(LocalControlAppName.cleaned("  My\n\tApp\u{2028}2 "), "My App 2")
            XCTAssertEqual(LocalControlAppName.cleaned("A\u{202E}cod\u{2066}e\u{200B}\u{0007}"), "Acode")
            XCTAssertEqual(LocalControlAppName.cleaned("日本語 приложение"), "日本語 приложение")
            for blank in ["", "   ", "\u{202E}\u{200D}", "\u{0301}", "\u{3164}"] {
                XCTAssertNil(LocalControlAppName.cleaned(blank))
            }
        }

        func testLimitsNames() throws {
            let long = try XCTUnwrap(LocalControlAppName.cleaned(String(repeating: "a", count: 500)))
            XCTAssertEqual(long, String(repeating: "a", count: 39) + "…")
            XCTAssertEqual(LocalControlAppName.cleaned(String(repeating: "a", count: 40))?.count, 40)
            let stacked = try XCTUnwrap(
                LocalControlAppName.cleaned("a" + String(repeating: "\u{0301}\u{0316}", count: 900))
            )
            XCTAssertLessThanOrEqual(stacked.unicodeScalars.count, 2 * LocalControlAppName.maximumCharacters)
        }

        // MARK: Programs

        func testNamesTheAppOrTheToolThatAsks() {
            func shown(_ path: String?) -> [String]? {
                LocalControlProgram(path: path).map { [$0.name, $0.path] }
            }
            XCTAssertEqual(
                shown("/Applications/OmniWM.app/Contents/MacOS/OmniWM"), ["OmniWM", "/Applications/OmniWM.app"]
            )
            XCTAssertEqual(
                shown("/Applications/A.app/Contents/Helpers/B.app/Contents/MacOS/B"), ["A", "/Applications/A.app"],
                "A helper counts as the app around it"
            )
            XCTAssertEqual(shown("/usr/bin/curl"), ["curl", "/usr/bin/curl"])
            XCTAssertEqual(shown("/tmp/tool.app"), ["tool.app", "/tmp/tool.app"], "A file, not an app")
            XCTAssertEqual(shown("/tmp/a\u{202E}b"), ["ab", "/tmp/ab"])
            for nothing in [nil, "", "curl", "/", "/tmp/\u{202E}"] {
                XCTAssertNil(shown(nothing))
            }
        }

        func testTheProgramIsShownAndSavedWithTheApp() throws {
            _ = try fixture.approve()
            XCTAssertEqual(prompt.program?.name, "OmniWM")
            XCTAssertEqual(fixture.reloaded().apps.first?.program?.name, "OmniWM")

            _ = access.request(name: "Other", from: LocalControlPeer(programPath: nil))
            XCTAssertNil(prompt.program)
            try answer(true)
            XCTAssertEqual(access.apps.last?.name, "Other")
            XCTAssertNil(access.apps.last?.program)
        }

        // MARK: Prompt

        func testReturnCannotApproveAndAllowWaits() async throws {
            var answers: [Bool] = []
            let prompt = LocalControlPrompt(allowDelay: .milliseconds(50))
            prompt.show(appName: "Mullion", program: nil) { answers.append($0) }
            defer { prompt.dismiss() }
            let panel = try XCTUnwrap(prompt.panel)
            XCTAssertFalse(panel.allowButton.isEnabled)
            panel.allowButton.performClick(nil)
            XCTAssertTrue(answers.isEmpty)

            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertFalse(panel.isKeyWindow, "The prompt doesn't take the keyboard")
            XCTAssertEqual(panel.allowButton.keyEquivalent, "")
            XCTAssertEqual(panel.denyButton.keyEquivalent, "")
            XCTAssertNil(panel.defaultButtonCell)
            XCTAssertIdentical(panel.initialFirstResponder, panel.denyButton)

            try await waitForAllow(panel)
            let returnKey = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
            XCTAssertFalse(panel.performKeyEquivalent(with: returnKey))
            panel.sendEvent(returnKey)
            XCTAssertTrue(answers.isEmpty)

            panel.allowButton.performClick(nil)
            panel.denyButton.performClick(nil)
            XCTAssertEqual(answers, [true], "One answer per question")
            XCTAssertNil(prompt.panel)
        }

        private func waitForAllow(_ panel: LocalControlPromptPanel) async throws {
            for _ in 0 ..< 500 where !panel.allowButton.isEnabled {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(panel.allowButton.isEnabled)
        }

        private func mouse(
            _ type: NSEvent.EventType, on button: NSButton, in panel: NSPanel, at time: TimeInterval, clicks: Int = 1
        ) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil),
                modifierFlags: [], timestamp: time, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: 1
            ))
        }

        /// Presses and releases the mouse on Allow, through the panel as AppKit would. Returns
        /// whether the panel let the press through to the button. The test goes by that because
        /// AppKit itself holds back clicks while no window can be key, as on a locked screen.
        private func click(
            _ panel: LocalControlPromptPanel, at time: TimeInterval, clicks: Int = 1
        ) throws -> Bool {
            let press = try mouse(.leftMouseDown, on: panel.allowButton, in: panel, at: time, clicks: clicks)
            let passed = LocalControlPromptPanel.countsAsAnswer(press, keySince: panel.keySince)
            // The release waits in the queue, where the button looks for it while it is pressed.
            try NSApp.postEvent(
                mouse(.leftMouseUp, on: panel.allowButton, in: panel, at: time, clicks: clicks), atStart: false
            )
            panel.sendEvent(press)
            while NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) != nil {}
            return passed
        }

        func testTheClickThatBringsThePanelForwardIsNotAnAnswer() async throws {
            var answers: [Bool] = []
            let prompt = LocalControlPrompt(allowDelay: .zero)
            prompt.show(appName: "Mullion", program: nil) { answers.append($0) }
            defer { prompt.dismiss() }
            let panel = try XCTUnwrap(prompt.panel)
            try await waitForAllow(panel)

            let first = ProcessInfo.processInfo.systemUptime
            XCTAssertFalse(try click(panel, at: first), "The first click only makes the panel key")
            XCTAssertNotNil(panel.keySince, "The panel takes the next click")
            // AppKit may make the panel key before it delivers the click that caused it.
            XCTAssertFalse(try click(panel, at: first), "Pressed before the panel was key")
            let later = ProcessInfo.processInfo.systemUptime + 0.01
            XCTAssertFalse(try click(panel, at: later, clicks: 2), "The second half of a double click")

            panel.resignKey()
            XCTAssertFalse(try click(panel, at: later + 1), "The user was elsewhere in between")
            XCTAssertTrue(answers.isEmpty)

            let last = ProcessInfo.processInfo.systemUptime + 0.01
            XCTAssertTrue(try click(panel, at: last), "A click on the active panel reaches the button")
            if answers.isEmpty { // AppKit held it back.
                panel.allowButton.performClick(nil)
            }
            XCTAssertEqual(answers, [true])
        }

        func testEscapeRefuses() {
            var answers: [Bool] = []
            let panel = LocalControlPrompt.makePanel(appName: "Mullion", program: nil) { answers.append($0) }
            panel.cancelOperation(nil)
            XCTAssertEqual(answers, [false])
        }
    }

    @MainActor
    private final class NoDisplays: LocalControlDisplays {
        let localControlDisplays: [LocalControlDisplay] = []

        func setLocalControlBrightness(_: Double, forUUID _: String) -> LocalControlDisplay? {
            nil
        }
    }
#endif
