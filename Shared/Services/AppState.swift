import Foundation
import Observation
import Supabase
import UserNotifications

@MainActor
@Observable
final class AppState {
    enum Phase { case loading, signedOut, signedIn }

    var phase: Phase = .loading
    // Cached to disk on every change so an offline launch can restore the
    // signed-in state instead of bouncing the user to the login screen.
    var currentMember: Member? { didSet { persistMember() } }
    var loginError: String?
    var isWorkingOnLogin = false

    // Per-tab unread counts. Any change re-syncs the home-screen app-icon badge
    // so it reflects the true total and clears to 0 once the member is caught up.
    var chatUnread = 0    { didSet { updateAppBadge() } }
    var eventsUnread = 0  { didSet { updateAppBadge() } }
    // Justice League only (always 0 in other apps).
    var triviaUnread = 0  { didSet { updateAppBadge() } }
    // Not "unread" but "still to do": pick 'ems the member hasn't picked yet.
    // Opening the MWR tab does NOT clear it — only making the picks does.
    var pickemTodo = 0    { didSet { updateAppBadge() } }
    // Bible tab badge: 1 while today's Bible Recap reading is unchecked. Tab-only —
    // deliberately left off the app-icon total so the icon reflects new activity.
    var bibleTodo = 0

    private var client: SupabaseClient { SupabaseManager.client }

    struct LoginResponse: Decodable {
        let accessToken: String
        let refreshToken: String
        let member: Member
        enum CodingKeys: String, CodingKey {
            case member
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
        }
    }

    // Restore a persisted session on launch, if any.
    func bootstrap() async {
        #if DEBUG
        // Testing affordance: auto-sign-in when a phone is injected via the
        // environment (SIMCTL_CHILD_AUTOLOGIN_PHONE). Never set in production.
        if let p = ProcessInfo.processInfo.environment["AUTOLOGIN_PHONE"], !p.isEmpty {
            await signIn(phone: p)
            if phase == .signedIn { return }
        }
        #endif
        do {
            let session = try await client.auth.session
            if let member = try await loadMember(for: session) {
                currentMember = member
                phase = .signedIn
                await PushManager.shared.onSignIn()
                return
            }
            // Reached the server but found no member row → genuinely off the
            // roster (e.g. removed). Clear any stale cache and show login.
            currentMember = nil
        } catch {
            // Couldn't reach the server or refresh the token. Only a
            // definitively-dead session should log the user out; a transient
            // problem (offline, timeout) keeps them signed in via the cached
            // member, and live data loads once the network returns.
            if !Self.isSessionPermanentlyInvalid(error), let cached = cachedMember() {
                currentMember = cached
                phase = .signedIn
                await PushManager.shared.onSignIn()
                return
            }
            if Self.isSessionPermanentlyInvalid(error) { currentMember = nil }
        }
        phase = .signedOut
    }

    // MARK: - Staying signed in

    private static let memberCacheKey = "cachedMemberV1"

    private func persistMember() {
        let defaults = UserDefaults.standard
        if let m = currentMember, let data = try? JSONEncoder().encode(m) {
            defaults.set(data, forKey: Self.memberCacheKey)
        } else {
            defaults.removeObject(forKey: Self.memberCacheKey)
        }
    }

    private func cachedMember() -> Member? {
        guard let data = UserDefaults.standard.data(forKey: Self.memberCacheKey) else { return nil }
        return try? JSONDecoder().decode(Member.self, from: data)
    }

    // Server codes that mean the persisted session can never be refreshed again,
    // so the user must sign in anew. Everything else — offline, timeouts, 500s —
    // is transient and must NOT sign the user out.
    private static let deadSessionCodes: Set<ErrorCode> = [
        .sessionNotFound, .sessionExpired,
        .refreshTokenNotFound, .refreshTokenAlreadyUsed,
        .userNotFound, .userBanned,
    ]

    private static func isSessionPermanentlyInvalid(_ error: Error) -> Bool {
        guard let authError = error as? AuthError else { return false }
        return deadSessionCodes.contains(authError.errorCode)
    }

    private func loadMember(for session: Session) async throws -> Member? {
        guard
            let raw = session.user.appMetadata["member_id"]?.stringValue,
            let memberId = UUID(uuidString: raw)
        else { return nil }

        let members: [Member] = try await client
            .from("members")
            .select()
            .eq("id", value: memberId)
            .limit(1)
            .execute()
            .value
        return members.first
    }

    func signIn(phone: String) async {
        loginError = nil
        isWorkingOnLogin = true
        defer { isWorkingOnLogin = false }

        do {
            let resp = try await callLogin(phone: phone)
            try await client.auth.setSession(
                accessToken: resp.accessToken,
                refreshToken: resp.refreshToken
            )
            currentMember = resp.member
            phase = .signedIn
            await PushManager.shared.onSignIn()
        } catch let e as LoginError {
            loginError = e.userMessage
        } catch {
            loginError = "Something went wrong. Check your connection and try again."
        }
    }

    func signOut() async {
        try? await client.auth.signOut()
        currentMember = nil
        phase = .signedOut
        PushManager.shared.onSignOut()
    }

    enum DeleteAccountError: Error { case lastAdmin, failed }

    // Permanently deletes the signed-in member's account and everything tied to it
    // (the delete_my_account RPC), then signs out locally. The server has already
    // removed the auth user, so only the local session needs clearing.
    func deleteAccount() async throws {
        do {
            try await client.rpc("delete_my_account").execute()
        } catch {
            if "\(error)".contains("last_admin") { throw DeleteAccountError.lastAdmin }
            throw DeleteAccountError.failed
        }
        try? await client.auth.signOut(scope: .local)
        currentMember = nil
        phase = .signedOut
        PushManager.shared.onSignOut()
    }

    // Returning from the background: make sure the auth token is still valid so
    // data queries don't fail with a stale session (which looked like the app
    // "lost" all its data). Accessing `.session` refreshes an expired token.
    // Only sign the user out if the session is *definitively* dead — a transient
    // failure (offline, timeout, server hiccup) must never bounce them to login.
    func onForeground() async {
        guard phase == .signedIn else { return }
        do {
            _ = try await client.auth.session
        } catch {
            if Self.isSessionPermanentlyInvalid(error) { await signOut() }
        }
    }

    // A member editing their own name + phone.
    func updateMyProfile(name: String, phone: String) async -> Bool {
        do {
            try await GroupService.updateMyProfile(name: name, phone: phone)
            await refreshMember()
            return true
        } catch {
            return false
        }
    }

    func setMyVenmo(_ username: String?) async -> Bool {
        do {
            try await GroupService.setMyVenmo(username)
            await refreshMember()
            return true
        } catch {
            return false
        }
    }

    // A member choosing their G.I. Joe avatar (fails if already taken).
    func setMyAvatar(_ id: String?) async -> Bool {
        do {
            try await GroupService.setMyAvatar(id)
            await refreshMember()
            return true
        } catch {
            return false
        }
    }

    // Refresh every tab's unread count from the server (call on launch and when
    // the app returns to the foreground). updateAppBadge runs even when nothing
    // changed, so a stale push badge gets cleared once the member is caught up.
    func refreshBadges() async {
        chatUnread   = (try? await GroupService.chatUnreadCount())   ?? chatUnread
        eventsUnread = (try? await GroupService.eventsUnreadCount()) ?? eventsUnread
        #if JUSTICE_LEAGUE
        triviaUnread = (try? await TriviaService.triviaUnreadCount()) ?? triviaUnread
        pickemTodo   = (try? await PickemService.outstandingCount())  ?? pickemTodo
        #endif
        bibleTodo    = (try? await BibleService.outstandingCount())   ?? bibleTodo
        updateAppBadge()
    }

    // Re-sync just the MWR badge — after the member makes/removes a pick.
    func refreshPickemBadge() async {
        #if JUSTICE_LEAGUE
        pickemTodo = (try? await PickemService.outstandingCount()) ?? pickemTodo
        #endif
    }

    // Mark a section read (opening its tab) and drop that tab's badge, then
    // resync the home-screen icon badge so it reflects being caught up here.
    func markChatRead() async {
        try? await GroupService.markChatRead()
        chatUnread = 0
        updateAppBadge()
    }
    func markEventsRead() async {
        try? await GroupService.markEventsRead()
        eventsUnread = 0
        updateAppBadge()
    }
    func markTriviaRead() async {
        #if JUSTICE_LEAGUE
        try? await TriviaService.markTriviaRead()
        #endif
        triviaUnread = 0
        updateAppBadge()
    }

    // Sync the home-screen icon badge to the true total across all tabs.
    func updateAppBadge() {
        let total = max(0, chatUnread + eventsUnread + triviaUnread + pickemTodo)
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(total) }
    }

    // Re-fetch the current member (roles may have changed).
    func refreshMember() async {
        guard let id = currentMember?.id else { return }
        let members: [Member]? = try? await client
            .from("members").select().eq("id", value: id).limit(1).execute().value
        if let m = members?.first { currentMember = m }
    }

    // MARK: - login edge function

    enum LoginError: Error {
        case notOnRoster, inactive, invalidPhone, server(String)
        var userMessage: String {
            switch self {
            case .notOnRoster: return "That number isn't on the roster yet. Ask the admin to add you."
            case .inactive:    return "Your access is currently turned off. Contact the admin."
            case .invalidPhone: return "That doesn't look like a valid phone number."
            case .server(let m): return m.isEmpty ? "Login failed. Try again." : m
            }
        }
    }

    private func callLogin(phone: String) async throws -> LoginResponse {
        var req = URLRequest(url: SupabaseManager.baseURL.appendingPathComponent("functions/v1/login"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Config.supabaseAnonKey, forHTTPHeaderField: "apikey")
        req.setValue("Bearer \(Config.supabaseAnonKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["phone": phone])

        let (data, response) = try await URLSession.shared.data(for: req)
        let http = response as? HTTPURLResponse

        if http?.statusCode == 200 {
            return try JSONDecoder().decode(LoginResponse.self, from: data)
        }

        // Map known error codes from the function.
        let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        switch code {
        case "not_on_roster": throw LoginError.notOnRoster
        case "inactive":      throw LoginError.inactive
        case "invalid_phone": throw LoginError.invalidPhone
        default:              throw LoginError.server("")
        }
    }
}
