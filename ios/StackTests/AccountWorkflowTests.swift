import XCTest
@testable import Stack

// MARK: - Test doubles

/// Answers every request from a closure, so API and store behaviour can be tested without a network.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
    nonisolated(unsafe) static var seen: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.append(request)
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

func stubSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return URLSession(configuration: configuration)
}

/// Parses a JSON document written inline in a test.
func parse(_ text: String) -> JSON {
    try! JSONDecoder().decode(JSON.self, from: Data(text.utf8))
}

func envelope(_ result: JSON) -> Data {
    try! JSONEncoder().encode(JSON.object(["ok": true, "data": ["result": result]]))
}

// MARK: - API client

final class APIClientTests: XCTestCase {
    private let origin = URL(string: "https://stack.example.com")!

    override func setUp() {
        StubProtocol.handler = nil
        StubProtocol.seen = []
    }

    func testCallReturnsTheResultAndSendsTheBearerToken() async throws {
        let api = APIClient(origin: origin, session: stubSession())
        api.adopt(token: "token-1")
        defer { api.forget() }
        StubProtocol.handler = { _ in (200, envelope(["answer": 42])) }
        let result = try await api.call("bootstrap")
        XCTAssertEqual(result["answer"].int, 42)
        XCTAssertEqual(StubProtocol.seen.last?.url?.path, "/function/bootstrap")
        XCTAssertEqual(StubProtocol.seen.last?.value(forHTTPHeaderField: "Authorization"), "Bearer token-1")
        let request = try XCTUnwrap(StubProtocol.seen.last)
        let id = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Request-Id"))
        XCTAssertNotNil(id.range(of: "^[a-f0-9]{32}$", options: .regularExpression))
        let client = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Stack-Client"))
        XCTAssertEqual(parse(client)["platform"].string, "swiftui-ios")
        XCTAssertFalse(parse(client)["os"].string.isEmpty)
    }

    func testServerErrorStringBecomesAnError() async {
        let api = APIClient(origin: origin, session: stubSession())
        StubProtocol.handler = { _ in (200, envelope(["error": "Choose a title and a future date."])) }
        do {
            _ = try await api.call("save_reminder")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Choose a title and a future date.")
        }
    }

    func testUnauthorizedIsRecognised() async {
        let api = APIClient(origin: origin, session: stubSession())
        StubProtocol.handler = { _ in (401, Data(#"{"ok":false,"error":{"message":"Expired"}}"#.utf8)) }
        do {
            _ = try await api.call("bootstrap")
            XCTFail("expected an error")
        } catch let failure as APIError {
            XCTAssertTrue(failure.isUnauthorized)
            XCTAssertEqual(failure.message, "Expired")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testUnreachableServerHasAReadableMessage() async {
        let api = APIClient(origin: origin, session: stubSession())
        StubProtocol.handler = { _ in throw URLError(.cannotConnectToHost) }
        do {
            _ = try await api.call("bootstrap")
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Cannot reach Stack"))
        }
    }

    func testAuthenticateStoresTheIssuedToken() async throws {
        let api = APIClient(origin: origin, session: stubSession())
        defer { api.forget() }
        StubProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/user/login")
            return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": ["token": "abc"]])))
        }
        try await api.authenticate(username: " Sam ", password: "password1", signUp: false)
        XCTAssertEqual(api.token, "abc")
        XCTAssertTrue(api.hasSession)
    }
}

// MARK: - Google sign-in

final class GoogleSignInTests: XCTestCase {
    private let valid = "https://accounts.google.com/o/oauth2/v2/auth?scope=openid%20email%20profile&code_challenge_method=S256&state=x"

    func testAcceptsGoogleAuthorizationWithTheExpectedScopes() throws {
        XCTAssertNoThrow(try GoogleSignIn.validate(valid))
    }

    func testAcceptsLiveFormEncodedScopesWithoutRewritingTheProviderURL() throws {
        let live = valid.replacingOccurrences(of: "%20", with: "+")
        XCTAssertEqual(try GoogleSignIn.validate(live).absoluteString, live)
        XCTAssertEqual(try GoogleSignIn.validate(valid.replacingOccurrences(of: "openid%20email", with: "openid+email")).absoluteString,
                       valid.replacingOccurrences(of: "openid%20email", with: "openid+email"))
    }

    func testFormDecodingStillRejectsLiteralPlusBroaderAndDuplicateScopes() {
        XCTAssertThrowsError(try GoogleSignIn.validate(valid.replacingOccurrences(of: "%20", with: "%2B")))
        let broad = valid.replacingOccurrences(of: "openid%20email%20profile", with: "openid+email+profile+gmail")
        XCTAssertThrowsError(try GoogleSignIn.validate(broad))
        XCTAssertThrowsError(try GoogleSignIn.validate(valid + "&%73cope=email"))
    }

    @MainActor
    func testLiveShapedBeginPendingPollAndTokenCompleteWithoutCredentials() async throws {
        let api = APIClient(origin: URL(string: "https://google-handoff.example.invalid")!, session: stubSession())
        let google = GoogleSignIn(api: api)
        google.cancel()
        StubProtocol.seen = []
        defer { google.cancel(); api.forget(); StubProtocol.handler = nil }
        let live = valid.replacingOccurrences(of: "%20", with: "+")
        var polls = 0
        StubProtocol.handler = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try JSONDecoder().decode(JSON.self, from: data)
            if request.url?.path == "/sso/google/begin" {
                XCTAssertEqual(body["mode"].string, "native")
                return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": ["ok": true, "poll": "fixture-poll", "url": .string(live)]])))
            }
            XCTAssertEqual(request.url?.path, "/sso/google/poll")
            XCTAssertEqual(body["poll"].string, "fixture-poll")
            polls += 1
            let result: JSON = polls == 1 ? ["ok": false, "token": "", "error": ""] : ["ok": true, "token": "fixture-session"]
            return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": result])))
        }
        var opened = false
        let handoff = try await google.begin(invite: "", link: false) { url in
            XCTAssertEqual(url.absoluteString, live)
            opened = true
            return true
        }
        XCTAssertTrue(opened)
        // The CI simulator is unsigned, so Keychain persistence needs signed-device acceptance.
        XCTAssertEqual(handoff.poll, "fixture-poll")
        let token = try await google.wait(for: handoff, isActive: { true })
        XCTAssertEqual(token, "fixture-session")
        XCTAssertEqual(polls, 2)
        XCTAssertNil(google.pending())
    }

    @MainActor
    func testRealProviderFailureStopsPollingAndClearsPending() async throws {
        let api = APIClient(origin: URL(string: "https://google-denied.example.invalid")!, session: stubSession())
        let google = GoogleSignIn(api: api)
        google.cancel()
        defer { google.cancel(); api.forget(); StubProtocol.handler = nil }
        StubProtocol.handler = { request in
            let result: JSON = request.url?.path == "/sso/google/begin"
                ? ["ok": true, "poll": "fixture-poll", "url": .string(self.valid)]
                : ["ok": false, "error": "provider denied"]
            return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": result])))
        }
        let handoff = try await google.begin(invite: "", link: false, open: { _ in true })
        do {
            _ = try await google.wait(for: handoff, isActive: { true })
            XCTFail("provider failure must stop polling")
        } catch GoogleSignInError.failed {
            XCTAssertNil(google.pending())
        }
    }

    func testRejectsOtherHostsSchemesAndPorts() {
        XCTAssertThrowsError(try GoogleSignIn.validate(valid.replacingOccurrences(of: "accounts.google.com", with: "evil.example")))
        XCTAssertThrowsError(try GoogleSignIn.validate(valid.replacingOccurrences(of: "https:", with: "http:")))
        XCTAssertThrowsError(try GoogleSignIn.validate(valid.replacingOccurrences(of: "accounts.google.com", with: "accounts.google.com:8443")))
        XCTAssertThrowsError(try GoogleSignIn.validate(valid.replacingOccurrences(of: "https://", with: "https://user@")))
    }

    func testRejectsBroaderPermissionsAndWeakChallenges() {
        XCTAssertThrowsError(try GoogleSignIn.validate(valid.replacingOccurrences(of: "openid%20email%20profile", with: "openid%20email%20profile%20gmail")))
        XCTAssertThrowsError(try GoogleSignIn.validate(valid.replacingOccurrences(of: "S256", with: "plain")))
        XCTAssertThrowsError(try GoogleSignIn.validate(valid + "&scope=email"))
    }
}

// MARK: - Models and forms

final class AccountStateTests: XCTestCase {
    private let sample: JSON = parse("""
    {
      "user_id": "u1",
      "profile": {"name": "Sam", "role": "Designer", "location": "NYC", "mode": "Remote", "notifications": true,
                  "graduation_month": "2027-05", "available_from": "",
                  "preferences": {"stage": "Student", "years": null, "modes": ["Remote"], "salary_min": 90000,
                                  "salary_period": "year", "exclude_companies": ["Acme", "Initech"], "soft": ["pay"]}},
      "applications": [{"id": "a1", "status": "Ready to apply", "created_at": 100, "resume_id": "",
                        "job": {"id": "j1", "title": "Engineer", "company": "Forma"},
                        "tailor": {"resume_id": "r1", "resume_name": "Resume.pdf", "ready": true}, "history": []}],
      "resumes": [{"id": "r1", "name": "Resume.pdf", "size": 10, "created_at": 1, "details_status": "Confirmed",
                   "format": {"kind": "upload", "label": "Your LaTeX"}, "processing": {"source": {"status": "completed"}}}],
      "agents": {"active": 1, "attention": 2, "runs": [{"id": "t1", "status": "review", "attention": true}],
                 "features": [{"key": "tailoring", "title": "Tailoring", "state": "ready", "kinds": ["resume"],
                               "checks": [{"key": "latex", "label": "LaTeX", "ok": false, "optional": false,
                                           "fix": "Upload", "action": "resume"}]}]},
      "tailored_resumes": [{"id": "t1", "name": "Tailored", "job_title": "Engineer", "company": "Forma", "pages": 1}]
    }
    """)

    func testReadsProfileApplicationsAndAgents() {
        let account = AccountState(raw: sample)
        XCTAssertEqual(account.userID, "u1")
        XCTAssertEqual(account.graduationMonth, "2027-05")
        XCTAssertEqual(account.applications.first?.tailorResumeID, "r1")
        XCTAssertEqual(account.applications.first?.tailorReady, true)
        XCTAssertEqual(account.activeRunCount, 1)
        XCTAssertEqual(account.attentionRunCount, 2)
        XCTAssertEqual(account.feature(forKind: "resume")?.missingRequired.first?.action, "resume")
        XCTAssertTrue(account.canTailor("r1"))
        XCTAssertEqual(account.tailored.first?.jobTitle, "Engineer")
    }

    /// Mirrors the server's `_tailor_source`: a PDF or DOCX is ready once its details are confirmed, in any
    /// built-in design; an older uploaded source file stays ready; nothing else is.
    func testTailorReadinessFollowsConfirmedDetailsNotUploadedSource() {
        let account = AccountState(raw: parse("""
        {"resumes": [
          {"id": "pdf", "name": "Resume.pdf", "details_status": "Review", "format": {"kind": "records", "template": "classic"}},
          {"id": "docx", "name": "Resume.docx", "details_status": "Confirmed", "format": {"kind": "records", "template": "deedy"}},
          {"id": "built", "name": "Built.pdf", "details_status": "Confirmed", "format": {"kind": "builtin", "template": "jake"}},
          {"id": "source", "name": "Old.pdf", "details_status": "Review", "format": {"kind": "upload"}},
          {"id": "new", "name": "New.pdf", "details_status": "Processing", "format": {"kind": ""}}
        ]}
        """))
        XCTAssertFalse(account.canTailor("pdf"))
        XCTAssertTrue(account.canTailor("docx"))
        XCTAssertTrue(account.canTailor("built"))
        XCTAssertTrue(account.canTailor("source"))
        XCTAssertFalse(account.canTailor("new"))
        XCTAssertFalse(account.canTailor("missing"))
    }

    func testFailedImportDoesNotStayMarkedAsProcessing() {
        var resume: JSON = ["details_status": "Processing", "processing": ["import": ["status": "failed"]]]
        XCTAssertEqual(ResumeItem(resume).detailsStatus, "Import failed")
        resume["processing"] = ["import": ["status": "queued"]]
        XCTAssertEqual(ResumeItem(resume).detailsStatus, "Processing")
        resume["details_status"] = "Confirmed"
        resume["processing"] = ["source": ["status": "failed"]]
        XCTAssertEqual(ResumeItem(resume).detailsStatus, "Confirmed")
    }

    /// The picker keeps Jake and offers the five requested designs, with the server's template keys.
    func testDesignPickerOffersTheSixBuiltInTemplates() {
        XCTAssertEqual(ResumeTemplate.all.map(\.key), ["jake", "awesome-cv", "bill-ryan", "sb2nov", "deedy", "jan-kuster"])
        XCTAssertEqual(ResumeTemplate.all.map(\.label), ["Jake's Resume", "Awesome-CV", "Bill Ryan's Elegant Resume",
                                                        "Sourabh Bajaj's Resume", "Deedy Resume", "Jan Kuster's Classic CV"])
        XCTAssertEqual(ResumeTemplate.label(for: "classic"), "Classic")
    }

    func testPreferenceFormRoundTripsForTheServer() {
        let form = PreferenceForm(AccountState(raw: sample).preferences)
        XCTAssertEqual(form.stage, "Student")
        XCTAssertEqual(form.years, "")
        XCTAssertEqual(form.salaryMin, "90000")
        XCTAssertEqual(form.excludeCompanies, "Acme, Initech")
        let json = form.json
        XCTAssertEqual(json["modes"].strings, ["Remote"])
        XCTAssertEqual(json["exclude_companies"].string, "Acme, Initech")
        XCTAssertEqual(json["soft"].strings, ["pay"])
    }
}

final class AgentLabelTests: XCTestCase {
    func testAttentionAndActiveTones() {
        XCTAssertEqual(AgentLabels.tone(for: "review"), .attention)
        XCTAssertEqual(AgentLabels.tone(for: "running"), .active)
        XCTAssertEqual(AgentLabels.tone(for: "completed"), .done)
        XCTAssertEqual(AgentLabels.tone(for: "cancelled"), .quiet)
    }

    func testTaskLabelsDescribeRequiredAction() {
        XCTAssertEqual(AgentLabels.runLabel(["status": "needs_input", "has_requests": false]), "Needs attention")
        XCTAssertEqual(AgentLabels.runLabel(["status": "needs_input", "has_requests": true]), "Needs answers")
        XCTAssertEqual(AgentLabels.runLabel(["status": "needs_input", "needs_resume_review": true]), "Resume setup needed")
    }
}

// MARK: - Calendar

final class ApplicationCalendarTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    func testDayKeyUsesTheCalendarsZone() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(ApplicationCalendar.dayKey(date, calendar: calendar), "2023-11-14")
    }

    func testActivityRemindersAndInterviewsLandOnTheirDays() {
        let application = Application(parse("""
        {"id": "a1", "created_at": 1700000000, "status": "Submitted",
         "job": {"title": "Engineer", "company": "Forma"},
         "history": [{"status": "Submitted", "at": 1700086400, "source": "User confirmed"}]}
        """))
        let reminder = Reminder(parse("""
        {"id": "r1", "target_type": "application", "target_id": "a1", "title": "Follow up", "due_at": 1700172800, "done": false}
        """))
        let interview = parse("""
        {"summary": "Panel", "application_id": "a1", "start": {"dateTime": "2023-11-17T15:00:00Z"}}
        """)
        let result = ApplicationCalendar.build(applications: [application], reminders: [reminder], interviews: [interview], calendar: calendar)
        XCTAssertEqual(result.activity["2023-11-14"], ["Forma · Engineer"])
        XCTAssertEqual(result.activity["2023-11-15"], ["Forma · Engineer · Submitted"])
        XCTAssertEqual(result.events["2023-11-16"]?.first?.title, "Follow up")
        XCTAssertEqual(result.events["2023-11-17"]?.first?.company, "Forma")
    }

    func testStreakCountsConsecutiveDaysEndingToday() {
        let today = Date(timeIntervalSince1970: 1_700_000_000)
        let yesterday = today.addingTimeInterval(-86_400)
        let activity = [
            ApplicationCalendar.dayKey(today, calendar: calendar): ["a"],
            ApplicationCalendar.dayKey(yesterday, calendar: calendar): ["b"],
        ]
        XCTAssertEqual(ApplicationCalendar.streak(activity: activity, today: today, calendar: calendar), 2)
        XCTAssertEqual(ApplicationCalendar.streak(activity: [:], today: today, calendar: calendar), 0)
    }
}

// MARK: - Store

@MainActor
final class AppStoreSessionTests: XCTestCase {
    private let origin = URL(string: "https://stack.example.com")!

    override func setUp() async throws {
        StubProtocol.handler = nil
        StubProtocol.seen = []
    }

    private func store() -> AppStore {
        let api = APIClient(origin: origin, session: stubSession())
        api.forget()
        let store = AppStore(api: api)
        store.authenticateGoogle = { _ in }
        store.isForeground = { true }
        return store
    }

    private func waitForGoogleInfo(_ store: AppStore) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while store.googleInfo["username"].string.isEmpty && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testRestoredSessionReachesTheAppBeforeReadingOptionalGoogleStatus() async {
        let store = store()
        store.api.adopt(token: "saved-session")
        StubProtocol.handler = { request in
            switch request.url?.path {
            case "/function/agent_admission": return (200, envelope(["admitted": true]))
            case "/function/bootstrap": return (200, envelope(["user_id": "existing-root"]))
            default: return (404, Data())
            }
        }
        await store.start()
        XCTAssertEqual(store.phase, .ready)
        XCTAssertEqual(store.account.userID, "existing-root")
        XCTAssertEqual(StubProtocol.seen.prefix(2).compactMap { $0.url?.path },
                       ["/function/agent_admission", "/function/bootstrap"])
        await store.signOut()
    }

    func testSwipeOnAClosedListingIsReportedApartFromOtherFailures() async {
        let store = store()
        store.api.adopt(token: "saved-session")
        func answer(swipe: JSON) {
            StubProtocol.handler = { request in
                switch request.url?.path {
                case "/function/agent_admission": return (200, envelope(["admitted": true]))
                case "/function/bootstrap": return (200, envelope(["user_id": "existing-root"]))
                case "/function/swipe": return (200, envelope(swipe))
                default: return (404, Data())
                }
            }
        }
        answer(swipe: ["error": "That listing closed, so it was removed from your deck.", "code": "listing_inactive"])
        await store.start()
        XCTAssertEqual(store.phase, .ready)
        let closed = await store.swipe(jobID: "job_1", save: true)
        XCTAssertEqual(closed, .closed("That listing closed, so it was removed from your deck."))
        XCTAssertTrue(store.error.isEmpty, "a closed listing is not an app failure")

        answer(swipe: ["error": "Invalid job or action."])
        let failed = await store.swipe(jobID: "job_2", save: true)
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(store.error, "Invalid job or action.")

        answer(swipe: ["user_id": "existing-root", "decisions": [["job_id": "job_1", "action": "pass"]]])
        let recorded = await store.swipe(jobID: "job_1", save: false)
        XCTAssertEqual(recorded, .recorded)
        XCTAssertTrue(store.account.decidedJobIDs.contains("job_1"))
        await store.signOut()
    }

    func testFailedStartupCanRetryWithTheSameSession() async {
        let store = store()
        store.api.adopt(token: "saved-session")
        StubProtocol.handler = { _ in throw URLError(.timedOut) }
        await store.start()
        XCTAssertEqual(store.phase, .startupFailed)
        XCTAssertEqual(store.api.token, "saved-session")
        XCTAssertFalse(store.restoringSession)
        XCTAssertFalse(store.error.isEmpty)

        StubProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer saved-session")
            switch request.url?.path {
            case "/function/agent_admission": return (200, envelope(["admitted": true]))
            case "/function/bootstrap": return (200, envelope(["user_id": "existing-root"]))
            default: return (404, Data())
            }
        }
        await store.start()
        XCTAssertEqual(store.phase, .ready)
        XCTAssertEqual(store.account.userID, "existing-root")
        XCTAssertTrue(store.error.isEmpty)
        await store.signOut()
    }

    func testSignInLoadsTheAccountAndSignOutClearsIt() async {
        let store = store()
        StubProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/user/login" {
                return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": ["token": "t"]])))
            }
            switch path {
            case "/function/auth_google_status": return (200, envelope(["username": "sam", "google": false]))
            case "/function/agent_admission": return (200, envelope(["admitted": true]))
            case "/function/bootstrap": return (200, envelope(["user_id": "u1", "profile": ["name": "Sam"]]))
            default: return (404, Data(#"{"ok":false}"#.utf8))
            }
        }
        await store.signIn(username: "sam", password: "password1", signUp: false)
        XCTAssertEqual(store.phase, .ready)
        XCTAssertEqual(store.account.name, "Sam")
        await waitForGoogleInfo(store)
        XCTAssertEqual(store.googleInfo["username"].string, "sam")

        await store.signOut()
        XCTAssertEqual(store.phase, .signedOut)
        XCTAssertFalse(store.account.isLoaded)
        XCTAssertFalse(store.api.hasSession)
    }

    func testAccountWithoutAnInvitationWaitsAtTheGate() async {
        let store = store()
        StubProtocol.handler = { request in
            switch request.url?.path ?? "" {
            case "/user/login": return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": ["token": "t"]])))
            case "/function/agent_admission": return (200, envelope(["admitted": false]))
            default: return (404, Data(#"{"ok":false}"#.utf8))
            }
        }
        await store.signIn(username: "sam", password: "password1", signUp: false)
        XCTAssertEqual(store.phase, .admission)
        XCTAssertFalse(store.account.isLoaded)
        await store.signOut()
    }

    func testGoogleHandoffAdoptsSessionAndLoadsTheSameAccountThroughAdmission() async {
        let store = store()
        store.google.cancel()
        let url = "https://accounts.google.com/o/oauth2/v2/auth?scope=openid+email+profile&code_challenge_method=S256&state=fixture"
        var polls = 0
        var opened = false
        store.authenticateGoogle = { provider in
            XCTAssertEqual(provider.absoluteString, url)
            opened = true
        }
        StubProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasPrefix("/sso/google/") {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                let result: JSON
                if path == "/sso/google/begin" {
                    result = ["ok": true, "poll": "fixture-poll", "url": .string(url)]
                } else {
                    polls += 1
                    result = polls == 1 ? ["ok": false, "error": ""] : ["ok": true, "token": "google-session"]
                }
                return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": result])))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer google-session")
            switch path {
            case "/function/auth_google_status": return (200, envelope(["username": "sam", "google": true]))
            case "/function/agent_admission": return (200, envelope(["admitted": true]))
            case "/function/bootstrap": return (200, envelope(["user_id": "existing-root", "profile": ["name": "Sam"]]))
            default: return (404, Data(#"{"ok":false}"#.utf8))
            }
        }
        await store.signInWithGoogle()
        XCTAssertTrue(opened)
        XCTAssertEqual(polls, 2)
        XCTAssertEqual(store.api.token, "google-session")
        XCTAssertEqual(store.phase, .ready)
        XCTAssertEqual(store.account.userID, "existing-root")
        await waitForGoogleInfo(store)
        XCTAssertTrue(store.googleInfo["google"].bool)
        XCTAssertFalse(store.googlePending)
        XCTAssertTrue(store.error.isEmpty)
        await store.signOut()
        StubProtocol.handler = nil
    }

    func testPersonalCallsAreRefusedBeforeSignIn() async {
        let store = store()
        do {
            _ = try await store.call("bootstrap")
            XCTFail("expected the call to be dropped")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(StubProtocol.seen.isEmpty)
    }

    func testGoogleSheetCancellationIsQuietAndAllowsRetry() async {
        let store = store()
        store.phase = .signedOut
        store.authenticateGoogle = { _ in throw CancellationError() }
        StubProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/sso/google/begin")
            let url = "https://accounts.google.com/o/oauth2/v2/auth?scope=openid+email+profile&code_challenge_method=S256&state=fixture"
            return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": ["ok": true, "poll": "fixture-poll", "url": .string(url)]])))
        }
        await store.signInWithGoogle()
        XCTAssertEqual(store.phase, .signedOut)
        XCTAssertFalse(store.googlePending)
        XCTAssertTrue(store.error.isEmpty)
        XCTAssertFalse(store.api.hasSession)
        XCTAssertNil(store.google.pending())
        await store.signInWithGoogle()
        XCTAssertEqual(StubProtocol.seen.count, 2)
        XCTAssertTrue(store.error.isEmpty)
        StubProtocol.handler = nil
    }

    func testCancelledGoogleSheetCannotFinishOrResetANewerAttempt() async {
        let store = store()
        store.phase = .signedOut
        StubProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/sso/google/begin", "a cancelled browser must never poll or adopt a session")
            let url = "https://accounts.google.com/o/oauth2/v2/auth?scope=openid+email+profile&code_challenge_method=S256&state=fixture"
            return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": ["ok": true, "poll": "fixture-poll", "url": .string(url)]])))
        }
        let firstOpened = expectation(description: "first sheet opened")
        let secondOpened = expectation(description: "second sheet opened")
        var firstResume: CheckedContinuation<Void, Never>?
        var secondResume: CheckedContinuation<Void, Never>?
        store.authenticateGoogle = { _ in
            await withCheckedContinuation { firstResume = $0; firstOpened.fulfill() }
        }
        let first = Task { await store.signInWithGoogle() }
        await fulfillment(of: [firstOpened], timeout: 2)
        store.cancelGoogle()
        store.authenticateGoogle = { _ in
            await withCheckedContinuation { secondResume = $0; secondOpened.fulfill() }
        }
        let second = Task { await store.signInWithGoogle() }
        await fulfillment(of: [secondOpened], timeout: 2)
        firstResume?.resume()
        await first.value
        XCTAssertTrue(store.googlePending)
        XCTAssertFalse(store.api.hasSession)
        XCTAssertTrue(store.error.isEmpty)
        store.cancelGoogle()
        secondResume?.resume()
        await second.value
        XCTAssertFalse(store.googlePending)
        XCTAssertTrue(store.error.isEmpty)
        StubProtocol.handler = nil
    }

    func testLateAnswerAfterSignOutIsDropped() async {
        let store = store()
        StubProtocol.handler = { request in
            switch request.url?.path ?? "" {
            case "/user/login": return (200, try JSONEncoder().encode(JSON.object(["ok": true, "data": ["token": "t"]])))
            case "/function/agent_admission": return (200, envelope(["admitted": true]))
            case "/function/bootstrap": return (200, envelope(["user_id": "u1", "profile": ["name": "Sam"]]))
            default: return (200, envelope(["late": true]))
            }
        }
        await store.signIn(username: "sam", password: "password1", signUp: false)
        let pending = Task { try await store.call("agent_settings") }
        await store.signOut()
        do {
            _ = try await pending.value
            XCTFail("a result for the previous session must not be delivered")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
