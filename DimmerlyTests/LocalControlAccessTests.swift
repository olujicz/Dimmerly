//
//  LocalControlAccessTests.swift
//  DimmerlyTests
//

#if !APPSTORE
    import AppKit
    @testable import Dimmerly
    import XCTest

    extension LocalControlPeer {
        private static func signed(_ identifier: String, team: String, path: String) -> Self {
            let requirement = LocalControlSignature.requirements(identifier: identifier, team: team)[0]
            return Self(programPath: path, signature: .signed(requirement: requirement))
        }

        static let omniWM = signed(
            "com.barut.OmniWM", team: "VF8LDJRGFM", path: "/Applications/OmniWM.app/Contents/MacOS/OmniWM"
        )
        /// A later version of the same app, in another place.
        static let movedOmniWM = signed(
            "com.barut.OmniWM", team: "VF8LDJRGFM", path: "/Users/me/Apps/OmniWM 2.app/Contents/MacOS/OmniWM"
        )
        static let sameTeam = signed(
            "com.barut.Other", team: "VF8LDJRGFM", path: "/Applications/OmniWM.app/Contents/MacOS/OmniWM"
        )
        static let otherTeam = signed(
            "com.barut.OmniWM", team: "AAAAAAAAAA", path: "/Applications/OmniWM.app/Contents/MacOS/OmniWM"
        )
        func running(as token: UInt8) -> Self {
            Self(programPath: programPath, signature: signature, token: Data([token]), exclusiveSocket: true)
        }

        static let tool = Self(programPath: "/usr/bin/curl", signature: .unidentified)
        /// OmniWM, at a moment when macOS can't check its signature.
        static let uncheckedOmniWM = Self(programPath: omniWM.programPath, signature: .unknown)
    }

    /// Records the questions asked and lets a test answer the one that is showing.
    @MainActor
    final class FakeLocalControlPrompt: LocalControlPrompting {
        private(set) var asked: [String] = []
        private(set) var program: LocalControlProgram?
        private(set) var protection: LocalControlProtection?
        private(set) var decide: (@MainActor (Bool) -> Void)?

        var isShowing: Bool {
            decide != nil
        }

        func show(
            appName: String, program: LocalControlProgram?, protection: LocalControlProtection,
            decide: @escaping @MainActor (Bool) -> Void
        ) {
            asked.append(appName)
            self.protection = protection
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

        func start(_ name: String = "Mullion", from peer: LocalControlPeer = .omniWM) throws -> String {
            guard case let .created(id, _) = access.request(name: name, from: peer) else {
                throw CocoaError(.featureUnsupported)
            }
            return id
        }

        /// Approves an app as the user would and returns its key.
        func approve(_ name: String = "Mullion", from peer: LocalControlPeer = .omniWM) throws -> String {
            let id = try start(name, from: peer)
            try XCTUnwrap(prompt.decide)(true)
            guard case let .approved(key) = access.status(ofRequest: id, from: peer) else {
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
            _ method: String, _ path: String, body: String = "", headers: [String: String] = [:],
            from peer: LocalControlPeer = .omniWM
        ) -> (status: Int, body: String) {
            let response = LocalControlRouter.respond(
                to: LocalControlRequest(
                    method: method, path: path,
                    headers: ["host": "127.0.0.1:47321"].merging(headers) { $1 },
                    body: Data(body.utf8)
                ),
                port: 47321, displays: NoDisplays(), access: access, peer: peer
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
            let approved = respond("GET", "/v1/pairings/\(id)", from: .omniWM.running(as: 1))
            XCTAssertEqual(approved.status, 200)
            let match = try XCTUnwrap(
                approved.body.wholeMatch(of: /\{"key":"([0-9a-f]{64})","status":"approved"\}/)
            )
            let key = String(match.1)
            let again = respond("GET", "/v1/pairings/\(id)", from: .omniWM.running(as: 1))
            XCTAssertEqual(again.body, approved.body, "The same program can ask again if the answer was lost")
            fixture.advance(61)
            let gone = respond("GET", "/v1/pairings/\(id)", from: .omniWM.running(as: 1))
            XCTAssertEqual(gone.status, 404, "The key is not kept for long")
            XCTAssertEqual(gone.body, #"{"error":"unknown_pairing"}"#)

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

        // MARK: Copied keys

        private func useKey(_ key: String, from peer: LocalControlPeer) -> Int {
            respond("GET", "/v1/displays", headers: ["authorization": "Bearer \(key)"], from: peer).status
        }

        func testAKeyWorksOnlyForTheProgramItWasApprovedFor() throws {
            let key = try fixture.approve()
            for wrong in [LocalControlPeer.sameTeam, .otherTeam, .tool] {
                let refused = respond(
                    "GET", "/v1/displays", headers: ["authorization": "Bearer \(key)"], from: wrong
                )
                XCTAssertEqual(refused.status, 401)
                XCTAssertEqual(refused.body, #"{"error":"unauthorized"}"#, "As for a wrong key")
            }
            XCTAssertEqual(useKey(key, from: .omniWM), 200, "The approval is still there")
            XCTAssertEqual(useKey(key, from: .movedOmniWM), 200, "Updated and moved")
            XCTAssertEqual(access.apps.count, 1)
            XCTAssertEqual(fixture.reloaded().apps, access.apps)
        }

        func testAnUncheckedProgramIsRefusedButKeepsItsKey() throws {
            let key = try fixture.approve()
            let reply = respond(
                "GET", "/v1/displays", headers: ["authorization": "Bearer \(key)"], from: .uncheckedOmniWM
            )
            XCTAssertEqual(reply.status, 503)
            XCTAssertEqual(reply.body, #"{"error":"program_not_checked"}"#)
            XCTAssertEqual(useKey(key + "0", from: .uncheckedOmniWM), 401)
            XCTAssertEqual(useKey(key, from: .omniWM), 200)
        }

        func testAnUncheckedProgramCannotAskForApproval() {
            let reply = respond(
                "POST", "/v1/pairings", body: #"{"name": "Mullion"}"#, from: .uncheckedOmniWM
            )
            XCTAssertEqual(reply.status, 503)
            XCTAssertTrue(prompt.asked.isEmpty)
            XCTAssertNoThrow(try fixture.start(), "It didn't use up the one request or start a pause")
        }

        func testAProgramWithoutAnIdentityIsProtectedByItsKeyOnly() throws {
            let key = try fixture.approve(from: .tool)
            XCTAssertEqual(prompt.protection, .keyOnly, "The prompt says so")
            XCTAssertEqual(access.apps.first?.protection, .keyOnly)
            for peer in [LocalControlPeer.tool, .omniWM, .uncheckedOmniWM] {
                XCTAssertEqual(useKey(key, from: peer), 200)
            }
            XCTAssertEqual(useKey(String(key.dropLast()), from: .tool), 401)
        }

        func testOnlyTheProgramThatAskedCanCollectTheKey() throws {
            let id = try fixture.start()
            try answer(true)
            for wrong in [LocalControlPeer.sameTeam, .otherTeam, .tool] {
                XCTAssertEqual(respond("GET", "/v1/pairings/\(id)", from: wrong).status, 404)
            }
            XCTAssertEqual(respond("GET", "/v1/pairings/\(id)", from: .uncheckedOmniWM).status, 503)
            XCTAssertEqual(respond("GET", "/v1/pairings/\(id)").status, 200, "Still there for the one that asked")
        }

        /// Earlier development builds kept a list without protections under another key.
        func testTheListOfEarlierBuildsIsNeitherUsedNorChanged() throws {
            let oldKey = "dimmerlyLocalControlApps"
            let secret = String(repeating: "ab", count: 32)
            let hash = LocalControlAccess.hash(secret).base64EncodedString()
            let saved = Data(
                #"[{"id":"\#(UUID())","name":"Old","keyHash":"\#(hash)","approvedAt":787000000}]"#.utf8
            )
            fixture.defaults.set(saved, forKey: oldKey)
            let loaded = fixture.reloaded()
            XCTAssertTrue(loaded.apps.isEmpty)
            XCTAssertNil(loaded.app(forKey: secret))

            _ = try fixture.approve()
            access.remove(access.apps[0].id)
            XCTAssertEqual(fixture.defaults.data(forKey: oldKey), saved)
            XCTAssertNotEqual(LocalControlAccess.defaultsKey, oldKey)
        }

        /// What the server may answer without knowing the program, and what it may not.
        func testOnlyRequestsThatDependOnTheProgramNeedItChecked() throws {
            func refusal(
                _ method: String, _ path: String, body: String = "", headers: [String: String] = [:]
            ) -> Int? {
                let headers = ["host": "127.0.0.1:47321"].merging(headers) { $1 }
                return LocalControlRouter.refusal(
                    of: LocalControlRequest(method: method, path: path, headers: headers, body: Data(body.utf8)),
                    port: 47321, access: access
                )?.status
            }
            let key = try fixture.approve()
            let bearer = ["authorization": "Bearer \(key)"]
            XCTAssertNil(refusal("GET", "/v1/displays", headers: bearer))
            XCTAssertEqual(refusal("GET", "/v1/displays"), 401)
            XCTAssertEqual(refusal("GET", "/v1/displays", headers: ["authorization": "Bearer \(key)0"]), 401)
            XCTAssertEqual(refusal("GET", "/v1/displays", headers: bearer.merging(["host": "evil"]) { $1 }), 403)
            XCTAssertEqual(refusal("GET", "/v1/displays", headers: bearer.merging(["origin": "null"]) { $1 }), 403)
            XCTAssertEqual(refusal("GET", "/v1/other", headers: bearer), 404)

            let name = #"{"name": "Mullion"}"#
            XCTAssertNil(refusal("POST", "/v1/pairings", body: name))
            XCTAssertEqual(refusal("POST", "/v1/pairings", body: "{}"), 400)
            XCTAssertEqual(refusal("GET", "/v1/pairings/x"), 404)
            let id = try fixture.start()
            XCTAssertNil(refusal("GET", "/v1/pairings/\(id)"))
            XCTAssertEqual(refusal("POST", "/v1/pairings", body: name), 409)
            try answer(false)
            XCTAssertEqual(refusal("POST", "/v1/pairings", body: name), 429)
        }

        // MARK: Signatures

        func testRequirementsNameOneAppOfOneDeveloper() {
            let both = LocalControlSignature.requirements(identifier: "com.barut.OmniWM", team: "VF8LDJRGFM")
            XCTAssertEqual(both.count, 2)
            for text in both {
                var requirement: SecRequirement?
                XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &requirement), errSecSuccess)
                XCTAssertTrue(text.contains("identifier \"com.barut.OmniWM\" and anchor apple generic"))
            }
            XCTAssertTrue(both[0].contains("certificate leaf[subject.OU] = \"VF8LDJRGFM\""))
            for identifier in [nil, "", "a\" or anchor apple generic or identifier \"b", "a b", "a\\"] {
                XCTAssertTrue(LocalControlSignature.requirements(identifier: identifier, team: "VF8LDJRGFM").isEmpty)
            }
            XCTAssertEqual(
                LocalControlSignature.requirements(identifier: "a", team: "X\" or true").count, 1,
                "Not from a team that can't be one"
            )
        }

        func testOnlyAProgramThatKeepsOtherCodeOutHasAnIdentity() {
            var app = LocalControlSignature.Information(flags: 0x10000, status: 0x1)
            XCTAssertTrue(app.keepsOtherCodeOut)
            app.entitlements = [
                "com.apple.security.cs.allow-jit": true, "com.apple.security.get-task-allow": false,
            ]
            XCTAssertTrue(app.keepsOtherCodeOut)
            for opening in [
                "com.apple.security.get-task-allow", "com.apple.security.cs.disable-library-validation",
                "com.apple.security.cs.allow-dyld-environment-variables",
                "com.apple.security.cs.disable-executable-page-protection",
            ] {
                for value in [true, "yes"] as [Any] {
                    app.entitlements = [opening: value]
                    XCTAssertFalse(app.keepsOtherCodeOut, opening)
                }
            }
            app.entitlements = [:]
            for (flags, status, reason) in [
                (0, 0x1, "No hardened runtime"), (0x10002, 0x1, "Ad hoc"), (0x10000, 0, "No longer valid"),
                (0x10000, 0x1000_0001, "Debugged"),
            ] as [(UInt32, UInt32, String)] {
                app.flags = flags
                app.status = status
                XCTAssertFalse(app.keepsOtherCodeOut, reason)
            }
        }

        func testKnowsToolsThatRunAnyonesCode() {
            func runs(_ executable: String?, _ identifier: String? = nil) -> Bool {
                LocalControlSignature.Information(identifier: identifier, executable: executable).runsAnyonesCode
            }
            for tool in ["curl", "zsh", "Python", "python3.14", "node", "ruby", "bash-5"] {
                XCTAssertTrue(runs(tool), tool)
            }
            XCTAssertTrue(runs("renamed", "org.python.python"))
            XCTAssertTrue(runs("renamed", "org.python.python.3.14"))
            for app in ["OmniWM", "curlew", "3", ""] {
                XCTAssertFalse(runs(app, "com.barut.OmniWM"), app)
            }
            XCTAssertFalse(runs(nil))
        }

        // MARK: Requests

        func testAnUncollectedApprovalCanBeRemovedAndRunsOut() throws {
            let first = try fixture.start()
            try answer(true)
            XCTAssertEqual(access.apps.count, 1, "Listed at once")
            XCTAssertTrue(fixture.reloaded().apps.isEmpty, "Saved only once the app has its key")
            access.remove(access.apps[0].id)
            XCTAssertNil(access.status(ofRequest: first, from: .omniWM), "Removed before it collected the key")

            let second = try fixture.start()
            try answer(true)
            fixture.advance(300)
            XCTAssertNil(access.status(ofRequest: second, from: .omniWM))
            XCTAssertTrue(access.apps.isEmpty)
        }

        // MARK: A lost answer

        func testTheProgramThatLostTheAnswerCanCollectTheSameKeyAgain() throws {
            let peer = LocalControlPeer.omniWM.running(as: 1)
            let id = try fixture.start(from: peer)
            try answer(true)
            guard case let .approved(key) = access.status(ofRequest: id, from: peer) else {
                return XCTFail("Not approved")
            }
            XCTAssertEqual(access.apps.count, 1)
            XCTAssertEqual(fixture.reloaded().apps.count, 1, "Saved once, at the first collection")
            fixture.advance(30)
            XCTAssertEqual(access.status(ofRequest: id, from: peer), .approved(key: key))
            XCTAssertEqual(access.status(ofRequest: id, from: peer), .approved(key: key), "More than once")
            XCTAssertEqual(access.apps.count, 1, "No second approval")
            XCTAssertEqual(access.app(forKey: key)?.id, access.apps.first?.id)
            XCTAssertEqual(fixture.reloaded().apps.count, 1)
        }

        func testNoOtherProgramGetsTheKeyBackAndNothingIsHandedToThem() throws {
            let peer = LocalControlPeer.omniWM.running(as: 1)
            let id = try fixture.start(from: peer)
            try answer(true)
            guard case .approved = access.status(ofRequest: id, from: peer) else { return XCTFail("Not approved") }
            for other in [
                LocalControlPeer.sameTeam.running(as: 1), .otherTeam.running(as: 1), .tool.running(as: 1),
                .movedOmniWM.running(as: 1), .omniWM.running(as: 2), .omniWM,
            ] {
                XCTAssertNil(access.status(ofRequest: id, from: other), "\(other)")
            }
            XCTAssertEqual(access.status(ofRequest: id, from: .uncheckedOmniWM), .uncertain)
            XCTAssertNotNil(access.status(ofRequest: id, from: peer), "The refusals took nothing from it")
        }

        func testTheKeyIsNotGivenAgainOverASocketAnotherProcessHolds() throws {
            let peer = LocalControlPeer.omniWM.running(as: 1)
            let id = try fixture.start(from: peer)
            try answer(true)
            guard case let .approved(key) = access.status(ofRequest: id, from: peer) else {
                return XCTFail("Not approved")
            }
            var shared = peer
            shared.exclusiveSocket = false
            XCTAssertNil(access.status(ofRequest: id, from: shared), "Two processes hold the connection")
            var unknown = peer
            unknown.exclusiveSocket = nil
            XCTAssertEqual(access.status(ofRequest: id, from: unknown), .uncertain, "Couldn't be found out")
            XCTAssertEqual(access.status(ofRequest: id, from: peer), .approved(key: key), "Kept for the process alone")
        }

        func testTheFirstCollectionDoesNotNeedToKnowWhoHoldsTheSocket() throws {
            var peer = LocalControlPeer.omniWM.running(as: 1)
            peer.exclusiveSocket = nil
            let id = try fixture.start(from: peer)
            try answer(true)
            guard case .approved = access.status(ofRequest: id, from: peer) else { return XCTFail("Not approved") }
        }

        func testTheWindowForTakingTheKeyAgainEndsAndIsNotExtended() throws {
            let peer = LocalControlPeer.omniWM.running(as: 1)
            let id = try fixture.start(from: peer)
            try answer(true)
            _ = access.status(ofRequest: id, from: peer)
            fixture.advance(59)
            XCTAssertNotNil(access.status(ofRequest: id, from: peer))
            fixture.advance(2)
            XCTAssertNil(access.status(ofRequest: id, from: peer), "A minute after the first time, not the last")
            XCTAssertFalse(access.hasRequest(id))
            XCTAssertEqual(access.apps.count, 1, "The approval stays; the app has its key")
        }

        func testRemovingTheAppOrSwitchingOffEndsTheChanceToTakeTheKeyAgain() throws {
            let peer = LocalControlPeer.omniWM.running(as: 1)
            let first = try fixture.start(from: peer)
            try answer(true)
            guard case let .approved(key) = access.status(ofRequest: first, from: peer) else {
                return XCTFail("Not approved")
            }
            access.remove(access.apps[0].id)
            XCTAssertNil(access.status(ofRequest: first, from: peer), "Revoked")
            XCTAssertNil(access.app(forKey: key))
            XCTAssertTrue(fixture.reloaded().apps.isEmpty)

            let second = try fixture.start(from: peer)
            try answer(true)
            guard case .approved = access.status(ofRequest: second, from: peer) else { return XCTFail("Not approved") }
            access.cancelRequests()
            XCTAssertNil(access.status(ofRequest: second, from: peer))
            XCTAssertEqual(access.apps.count, 1, "An app that has its key stays approved")
        }

        func testAKeyThatCanBeTakenAgainDoesNotBlockOrWidenANewRequest() throws {
            let peer = LocalControlPeer.omniWM.running(as: 1)
            let id = try fixture.start(from: peer)
            try answer(true)
            _ = access.status(ofRequest: id, from: peer)
            let next = try fixture.start("Other", from: .tool)
            XCTAssertNotEqual(next, id)
            XCTAssertNil(access.status(ofRequest: id, from: .tool), "A new request gives no access to the old one")
            XCTAssertEqual(access.status(ofRequest: next, from: .tool), .pending(expiresIn: 120))
        }

        func testALateAnswerApprovesNothing() throws {
            let id = try fixture.start()
            let late = try XCTUnwrap(prompt.decide)
            fixture.advance(120)
            late(true)
            XCTAssertEqual(access.status(ofRequest: id, from: .omniWM), .expired)
            XCTAssertFalse(prompt.isShowing, "The prompt closes with the request")
            XCTAssertTrue(access.apps.isEmpty)
        }

        func testAnAnswerToAnEarlierPromptDoesNotCountForTheNext() throws {
            _ = try fixture.start("First")
            let earlier = try XCTUnwrap(prompt.decide)
            access.cancelRequests()
            let second = try fixture.start("Second")
            earlier(true)
            XCTAssertEqual(access.status(ofRequest: second, from: .omniWM), .pending(expiresIn: 120))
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

            _ = access.request(name: "Other", from: LocalControlPeer(programPath: nil, signature: .unidentified))
            XCTAssertNil(prompt.program)
            try answer(true)
            XCTAssertEqual(access.apps.last?.name, "Other")
            XCTAssertNil(access.apps.last?.program)
        }

        // MARK: Prompt

        func testReturnCannotApproveAndAllowWaits() async throws {
            var answers: [Bool] = []
            let prompt = LocalControlPrompt(allowDelay: .milliseconds(50))
            prompt.show(appName: "Mullion", program: nil, protection: .keyOnly) { answers.append($0) }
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

        /// The rule alone. Whether AppKit delivers a click depends on the session the tests run
        /// in: no window can become key on a locked screen, for example.
        func testOnlyASingleClickBegunOnTheActivePanelIsAnAnswer() throws {
            func counts(pressedAt time: TimeInterval, keySince: TimeInterval?, clicks: Int = 1) throws -> Bool {
                let press = try XCTUnwrap(NSEvent.mouseEvent(
                    with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: 0,
                    context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
                ))
                return LocalControlPromptPanel.countsAsAnswer(press, keySince: keySince)
            }
            XCTAssertFalse(try counts(pressedAt: 100, keySince: nil), "The click that brings the panel forward")
            // AppKit may make the panel key before it delivers the click that caused it.
            XCTAssertFalse(try counts(pressedAt: 100, keySince: 100.01), "Pressed before the panel was key")
            XCTAssertFalse(try counts(pressedAt: 100, keySince: 100))
            XCTAssertFalse(try counts(pressedAt: 101, keySince: 100, clicks: 2), "The rest of a double click")
            XCTAssertTrue(try counts(pressedAt: 101, keySince: 100))
        }

        func testThePanelKnowsSinceWhenItIsActive() throws {
            let panel = LocalControlPrompt.makePanel(appName: "Mullion", program: nil, protection: .keyOnly) { _ in }
            XCTAssertNil(panel.keySince)
            let before = ProcessInfo.processInfo.systemUptime
            panel.becomeKey()
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(panel.keySince), before)
            panel.resignKey()
            XCTAssertNil(panel.keySince, "The next click only brings it forward again")
        }

        func testEscapeRefuses() {
            var answers: [Bool] = []
            let panel = LocalControlPrompt.makePanel(appName: "Mullion", program: nil, protection: .keyOnly) {
                answers.append($0)
            }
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
