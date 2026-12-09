import Foundation
import Observation
import UIKit
import UserNotifications

/// What became of a save or pass on a job card.
enum SwipeOutcome: Equatable {
    case recorded
    /// The listing closed after the deck was loaded, so it can never be saved; the message says so.
    case closed(String)
    case failed
}

/// The signed-in account and the actions that change it. Every mutation returns a fresh snapshot,
/// which replaces `account`, so views only ever render what the server last confirmed.
@MainActor
@Observable
final class AppStore {
    enum Phase { case starting, startupFailed, signedOut, admission, ready }

    let api: APIClient
    let prep: PrepTransport
    let google: GoogleSignIn
    let googleConnection: GoogleConnection
    let apple: AppleSignIn
    let googleBrowser = GoogleAuthSession()
    let jobFeedCache: JobFeedCache

    var phase: Phase = .starting
    var account = AccountState()
    var busy = false
    var error = ""
    var notice = ""
    /// `auth_google_status`: username, whether Google is linked, and whether recovery is possible.
    var googleInfo: JSON = [:]
    var googlePending = false
    var pendingInvite = ""
    /// A record a tapped notification asked to open; the owning tab consumes it.
    var pendingOpen: [String: String] = [:]
    var linkedDestination: String?
    /// Session-only public-profile drafts; never written to an external profile.
    var profileDrafts: [String: String] = [:]
    var rewriteDrafts: [String: SavedRewriteReview] = [:]
    /// Tests substitute only the browser presentation; server session retrieval still executes.
    var authenticateGoogle: ((URL) async throws -> Void)?
    var isForeground: () -> Bool = { UIApplication.shared.applicationState == .active }

    private var refreshing = false
    private(set) var restoringSession = false
    private var googleInfoTask: Task<Void, Never>?
    private var epoch = 0
    private(set) var sessionGeneration = 0
    private var swipeChain: Task<Void, Never>?
    private var pendingSwipes = 0
    private var googleAttempt = UUID()

    init(api: APIClient = APIClient(origin: APIClient.configuredOrigin), jobFeedCache: JobFeedCache = JobFeedCache()) {
        self.api = api
        self.jobFeedCache = jobFeedCache
        self.prep = PrepTransport(api: api)
        self.google = GoogleSignIn(api: api)
        self.googleConnection = GoogleConnection(api: api)
        self.apple = AppleSignIn(api: api)
    }

    // MARK: Session

    func start() async {
        guard !restoringSession, phase == .starting || phase == .startupFailed else { return }
        restoringSession = true
        error = ""
        defer { restoringSession = false }
        if let handoff = google.pending() {
            await finishGoogle(handoff)
            return
        }
        guard api.hasSession else { phase = .signedOut; return }
        await completeLogin()
    }

    func signIn(username: String, password: String, signUp: Bool, invite: String = "") async {
        guard !busy, !googlePending else { return }
        guard username.trimmingCharacters(in: .whitespaces).count >= 3, password.count >= 8 else {
            error = "Use a username of at least 3 characters and a password of at least 8."
            return
        }
        busy = true
        error = ""
        defer { busy = false }
        do {
            try await api.authenticate(username: username, password: password, signUp: signUp)
            pendingInvite = invite.trimmingCharacters(in: .whitespaces)
            await completeLogin()
        } catch { fail(error) }
    }

    func acceptInvitation(_ code: String) async {
        guard !busy else { return }
        let generation = sessionGeneration
        busy = true
        error = ""
        defer { if generation == sessionGeneration { busy = false } }
        do {
            let trimmed = code.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { try await api.call("agent_accept_invite", ["invite": .string(trimmed)]) }
            guard generation == sessionGeneration else { return }
            await completeLogin()
        } catch { fail(error) }
    }

    private func completeLogin() async {
        let generation = sessionGeneration
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        func remainingTime() throws -> TimeInterval {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                throw APIError(message: "Stack took too long to load. Please retry.", failureCategory: "network timeout")
            }
            return remaining
        }
        do {
            if !pendingInvite.isEmpty {
                let invite = pendingInvite
                try await api.call("agent_accept_invite", ["invite": .string(invite)], timeout: remainingTime())
                guard generation == sessionGeneration else { return }
                pendingInvite = ""
            }
            startupTrace("requesting admission")
            let admission = try await api.call("agent_admission", timeout: remainingTime())
            guard generation == sessionGeneration else { return }
            if admission["admitted"].bool {
                startupTrace("requesting account")
                let snapshot = try await api.call("bootstrap", timeout: remainingTime())
                guard generation == sessionGeneration else { return }
                account = AccountState(raw: snapshot)
                phase = .ready
                startupTrace("account ready")
            } else {
                phase = .admission
            }
            refreshGoogleInfo()
            if phase == .ready { await reconcileReminders(ask: false) }
        } catch let failure as APIError where failure.isUnauthorized && generation == sessionGeneration {
            await signOut()
            error = "Your session expired. Please sign in again."
        } catch is CancellationError {
        } catch {
            guard generation == sessionGeneration else { return }
            fail(error)
            if phase == .starting || phase == .signedOut { phase = .startupFailed }
            startupTrace("failed: " + ((error as? APIError)?.failureCategory ?? "request failed"))
        }
    }

    private func startupTrace(_ event: String) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--stack-startup-diagnostics") {
            print("Stack startup: \(event)")
        }
        #endif
    }

    private func refreshGoogleInfo() {
        let generation = sessionGeneration
        googleInfoTask?.cancel()
        googleInfoTask = Task { [weak self] in
            guard let self, !Task.isCancelled, generation == self.sessionGeneration else { return }
            if let info = try? await self.api.call("auth_google_status", timeout: 3),
               !Task.isCancelled, generation == self.sessionGeneration {
                self.googleInfo = info
            }
        }
    }

    func deleteAccount() async -> Bool {
        guard !busy else { return false }
        busy = true
        error = ""
        defer { busy = false }
        do {
            try FileResumeDraftStore.shared.remove(userID: account.userID)
            try RecordingStore.remove(owner: account.userID)
            try PrepDraftStore().remove(owner: account.userID)
            try jobFeedCache.removeForAccountDeletion()
            #if DEBUG
            try PrepTrace.remove()
            #endif
            URLCache.shared.removeAllCachedResponses()
            let deleted = try await api.call("account_delete", timeout: 110)
            guard deleted["deleted"].bool else { throw APIError(message: "Account deletion did not finish. Please retry.") }
            await signOut()
            notice = "Your account and data were deleted."
            return true
        } catch {
            fail(error)
            return false
        }
    }

    func signOut() async {
        epoch += 1
        sessionGeneration += 1
        swipeChain?.cancel()
        swipeChain = nil
        pendingSwipes = 0
        busy = false
        google.cancel()
        googleBrowser.cancel()
        googleAttempt = UUID()
        googleConnection.cancel()
        googleInfoTask?.cancel()
        googleInfoTask = nil
        apple.cancel()
        googlePending = false
        googleInfo = [:]
        pendingInvite = ""
        pendingOpen = [:]
        profileDrafts = [:]
        rewriteDrafts = [:]
        AgentDrafts.removeAll()
        if phase == .ready {
            UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        }
        RecordingStore.removeAll()
        VideoLibraryStore.removeAll()
        jobFeedCache.remove()
        api.forget()
        prep.resetCatalog()
        account = AccountState()
        error = ""
        notice = ""
        phase = .signedOut
    }

    // MARK: Data

    /// Quietly re-reads the account; used on foreground and on a timer.
    func refresh() async {
        guard phase == .ready, !busy, !refreshing, pendingSwipes == 0 else { return }
        refreshing = true
        let observed = epoch
        let generation = sessionGeneration
        defer { refreshing = false }
        do {
            let latest = try await api.call("bootstrap")
            if observed == epoch, !busy { account = AccountState(raw: latest) }
            await reconcileReminders(ask: false)
        } catch let failure as APIError where failure.isUnauthorized && generation == sessionGeneration {
            await signOut()
            error = "Your session expired. Please sign in again."
        } catch {}
    }

    /// Calls an endpoint that answers with a new account snapshot.
    @discardableResult
    func mutate(_ endpoint: String, _ args: JSON, notice message: String = "Saved to your Stack.", askNotifications: Bool = false, timeout: TimeInterval = 25) async -> Bool {
        guard phase == .ready, !busy, pendingSwipes == 0 else { return false }
        let generation = sessionGeneration
        busy = true
        error = ""
        notice = ""
        epoch += 1
        defer { if generation == sessionGeneration { busy = false } }
        do {
            let snapshot = try await api.call(endpoint, args, timeout: timeout)
            guard generation == sessionGeneration, phase == .ready else { return false }
            account = AccountState(raw: snapshot)
            notice = message
            await reconcileReminders(ask: askNotifications)
            return true
        } catch let failure as APIError where failure.isUnauthorized && generation == sessionGeneration {
            await signOut()
            error = "Your session expired. Please sign in again."
        } catch { if generation == sessionGeneration { fail(error) } }
        return false
    }

    /// Saves (`apply`) or passes a job. Swipes run one after another so quick successive swipes all land.
    func swipe(jobID: String, save: Bool) async -> SwipeOutcome {
        guard phase == .ready, !busy else { return .failed }
        let generation = sessionGeneration
        let previous = swipeChain
        pendingSwipes += 1
        epoch += 1
        let task = Task { [self] () -> SwipeOutcome in
            await previous?.value
            guard generation == sessionGeneration, phase == .ready, !Task.isCancelled else { return .failed }
            defer { if generation == sessionGeneration { pendingSwipes -= 1 } }
            do {
                let snapshot = try await api.call("swipe", ["job_id": .string(jobID), "action": save ? "apply" : "pass"])
                guard generation == sessionGeneration, phase == .ready, !Task.isCancelled else { return .failed }
                account = AccountState(raw: snapshot)
                return .recorded
            } catch let failure as APIError where failure.code == "listing_inactive" {
                return .closed(failure.message)
            } catch {
                if generation == sessionGeneration { fail(error) }
                return .failed
            }
        }
        swipeChain = Task { _ = await task.value }
        return await task.value
    }

    // MARK: Apple

    func signInWithApple(window: UIWindow) async {
        guard !busy, !googlePending else { return }
        let generation = sessionGeneration
        busy = true
        error = ""
        defer { if generation == sessionGeneration { busy = false } }
        do {
            let result = try await apple.perform(window: window)
            guard generation == sessionGeneration else { return }
            let token = result["token"].string
            guard result["ok"].bool, !token.isEmpty else {
                throw APIError(message: "Apple sign-in did not return a Stack session. Please retry.")
            }
            api.adopt(token: token)
            await completeLogin()
        } catch is CancellationError {
        } catch { if generation == sessionGeneration { fail(error) } }
    }

    // MARK: Google

    /// Signs in with Google, or links Google to the signed-in account when `link` is true.
    func signInWithGoogle(link: Bool = false, invite: String = "") async {
        guard !googlePending, !busy else { return }
        if link { guard phase == .ready || phase == .admission else { return } }
        googlePending = true
        let attempt = UUID()
        googleAttempt = attempt
        error = ""
        notice = ""
        do {
            let handoff = try await google.begin(invite: invite.trimmingCharacters(in: .whitespaces), link: link) { url in
                if let authenticate = self.authenticateGoogle { try await authenticate(url) }
                else { _ = try await self.googleBrowser.authenticate(provider: url, origin: self.api.origin) }
                return true
            }
            guard googleAttempt == attempt else { return }
            await finishGoogle(handoff)
        } catch is CancellationError {
            guard googleAttempt == attempt else { return }
            google.cancel()
            googlePending = false
        } catch {
            guard googleAttempt == attempt else { return }
            google.cancel()
            googlePending = false
            fail(error)
        }
    }

    private func finishGoogle(_ handoff: GoogleHandoff) async {
        let attempt = googleAttempt
        googlePending = true
        defer { if googleAttempt == attempt { googlePending = false } }
        do {
            let token = try await google.wait(for: handoff, isActive: isForeground)
            guard googleAttempt == attempt, !Task.isCancelled else { return }
            api.adopt(token: token)
            sessionGeneration += 1
            pendingInvite = handoff.invite
            await completeLogin()
            if handoff.link, phase == .ready { notice = "Google sign-in is linked to this Stack account." }
        } catch is CancellationError {
            guard googleAttempt == attempt else { return }
            if phase == .starting { phase = api.hasSession ? .starting : .signedOut }
        } catch {
            guard googleAttempt == attempt else { return }
            fail(error)
            if phase == .starting { phase = api.hasSession ? .starting : .signedOut }
            if phase == .starting { await completeLogin() }
        }
    }

    func cancelGoogle() {
        googleAttempt = UUID()
        google.cancel()
        googleBrowser.cancel()
        googlePending = false
        if phase == .starting { phase = api.hasSession ? .starting : .signedOut }
    }

    /// Links Google to the original Stack account by confirming its credentials.
    func recoverGoogle(username: String, password: String) async {
        guard !busy else { return }
        busy = true
        error = ""
        defer { busy = false }
        do {
            let result = try await api.call("auth_google_recover", ["username": .string(username), "password": .string(password)])
            guard !result["token"].string.isEmpty else { throw APIError(message: "Sign-in did not return a session.") }
            api.adopt(token: result["token"].string)
            sessionGeneration += 1
            phase = .starting
            await completeLogin()
            if phase == .ready { notice = "Google is linked to your original account." }
        } catch { fail(error) }
    }

    // MARK: Requests

    /// A personal API call that is dropped (throws `CancellationError`) when the account changed while
    /// it ran, and signs out on an expired session.
    @discardableResult
    func call(_ name: String, _ args: JSON = [:], timeout: TimeInterval = 25, linkedin: Bool = false) async throws -> JSON {
        let minimal = linkedin || api.isLinkedInCall(name, args) || account.runViews.contains { $0["id"] == args["id"] && $0["kind"].string == "linkedin" }
        if minimal { return try await api.call(name, args, timeout: timeout, linkedin: true) }
        guard phase == .ready || phase == .admission else { throw CancellationError() }
        let generation = sessionGeneration
        do {
            let result = try await api.call(name, args, timeout: timeout)
            guard generation == sessionGeneration, phase == .ready || phase == .admission else { throw CancellationError() }
            return result
        } catch let failure as APIError where failure.isUnauthorized && generation == sessionGeneration {
            await signOut()
            error = "Your session expired. Please sign in again."
            throw CancellationError()
        }
    }

    /// Like `call`, but returns the new account snapshot and stores it.
    @discardableResult
    func callAccount(_ name: String, _ args: JSON = [:], timeout: TimeInterval = 25) async throws -> JSON {
        guard phase == .ready else { throw CancellationError() }
        guard !busy, pendingSwipes == 0 else {
            throw APIError(message: "Wait for the current change to finish, then try again.")
        }
        let generation = sessionGeneration
        busy = true
        epoch += 1
        defer { if generation == sessionGeneration { busy = false } }
        let result = try await call(name, args, timeout: timeout)
        guard generation == sessionGeneration, phase == .ready else { throw CancellationError() }
        account = AccountState(raw: result)
        await reconcileReminders(ask: false)
        return result
    }

    func fail(_ failure: Error) {
        if failure is CancellationError { return }
        error = failure.localizedDescription
    }

    // MARK: Reminders

    /// Schedules follow-up alerts and the daily accountability reminders.
    func reconcileReminders(ask: Bool) async {
        await reconcileFollowUps(ask: ask)
        _ = await reconcileNudges(ask: false)
    }

    /// Removes this device's pending follow-up alerts, leaving accountability reminders in place.
    private func removeFollowUps(_ center: UNUserNotificationCenter) async {
        let ids = await center.pendingNotificationRequests().map(\.identifier)
            .filter { $0.hasPrefix("stack-") && !$0.hasPrefix(Nudge.prefix) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    /// Schedules a local alert for each open reminder.
    private func reconcileFollowUps(ask: Bool) async {
        let generation = sessionGeneration
        guard account.notificationsOn || ask else {
            await removeFollowUps(UNUserNotificationCenter.current())
            return
        }
        let center = UNUserNotificationCenter.current()
        var settings = await center.notificationSettings()
        guard generation == sessionGeneration, phase == .ready else { return }
        if ask, settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            settings = await center.notificationSettings()
            guard generation == sessionGeneration, phase == .ready else { return }
        }
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            if ask { notice = "Reminder saved. Enable notifications in iPhone Settings to receive alerts." }
            return
        }
        await removeFollowUps(center)
        let now = Date().timeIntervalSince1970
        for reminder in account.reminders where !reminder.done && reminder.dueAt > now {
            let content = UNMutableNotificationContent()
            content.title = "Stack · Follow up"
            content.body = reminder.title
            content.userInfo = ["target_type": reminder.targetType, "target_id": reminder.targetID, "user_id": account.userID]
            let interval = max(1, reminder.dueAt - now)
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let request = UNNotificationRequest(identifier: "stack-\(account.userID)-\(reminder.id)", content: content, trigger: trigger)
            try? await center.add(request)
            if generation != sessionGeneration {
                center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
                return
            }
        }
    }

    // MARK: Accountability reminders

    enum NudgeOutcome: Equatable { case scheduled(Int), off, denied }

    /// Replaces the accountability reminders with the saved settings and current counts. With `ask`, a first
    /// enable asks for notification permission; a denial is reported so the screen can point to Settings.
    func reconcileNudges(ask: Bool) async -> NudgeOutcome {
        let generation = sessionGeneration
        let owner = account.userID
        let center = UNUserNotificationCenter.current()
        let stale = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(Nudge.prefix) }
        center.removePendingNotificationRequests(withIdentifiers: stale)
        let settings = NudgeSettings.load(for: owner)
        guard settings.enabled, !owner.isEmpty, phase == .ready else { return .off }
        var status = await center.notificationSettings().authorizationStatus
        if ask, status == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            status = await center.notificationSettings().authorizationStatus
        }
        guard generation == sessionGeneration else { return .off }
        guard status == .authorized || status == .provisional else { return .denied }
        let now = Date().timeIntervalSince1970
        let due = account.reminders.filter { !$0.done && $0.dueAt <= now + 86_400 }.count
        let plan = Nudge.plan(settings, followUpsDue: due, applications: account.applications.count)
        for nudge in plan {
            try? await center.add(nudge.request(owner: owner))
            if generation != sessionGeneration {
                center.removePendingNotificationRequests(withIdentifiers: plan.map { $0.request(owner: owner).identifier })
                return .off
            }
        }
        return .scheduled(plan.count)
    }
}
