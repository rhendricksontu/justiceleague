import SwiftUI
import Supabase

struct MainTabView: View {
    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection = 7   // Bible (first tab, opens on launch)
    // An event id tapped from a Comms card, to open directly in the Ops tab.
    @State private var pendingOpsEvent: UUID?
    @State private var pendingRecipe: UUID?
    @State private var pendingSignup: UUID?
    @ObservedObject private var pushRouter = PushRouter.shared

    @StateObject private var keyboard = KeyboardWatcher()

    // Tab order for the custom bar. Tags are unchanged from the old system tab bar so
    // badge/read logic, push routes and START_TAB keep working.
    // Tags 8 (Recipes) and 9 (Sign-Ups) are Better Half only.
    private var tabItems: [AppTabItem] {
        #if JUSTICE_LEAGUE
        [
            AppTabItem(tag: 7, title: "Bible", icon: "book.fill", badge: app.bibleTodo),
            AppTabItem(tag: 2, title: "Memos", icon: "doc.text.fill"),
            AppTabItem(tag: 4, title: "Comms", icon: "bubble.left.and.bubble.right.fill", badge: app.chatUnread),
            AppTabItem(tag: 5, title: "Ops", icon: "calendar", badge: app.eventsUnread),
            AppTabItem(tag: 0, title: "Intel", icon: "target", badge: app.triviaUnread),
            AppTabItem(tag: 6, title: "MWR", icon: "trophy.fill", badge: app.pickemTodo),
        ]
        #else
        [
            AppTabItem(tag: 7, title: "Bible", icon: "book.fill", badge: app.bibleTodo),
            AppTabItem(tag: 2, title: "Prayer", icon: "asset:PrayingHands"),
            AppTabItem(tag: 4, title: "Chat", icon: "bubble.left.and.bubble.right.fill", badge: app.chatUnread),
            AppTabItem(tag: 5, title: "Calendar", icon: "calendar", badge: app.eventsUnread),
            AppTabItem(tag: 9, title: "Sign-Ups", icon: "list.clipboard.fill"),
            AppTabItem(tag: 8, title: "Recipes", icon: "book.closed.fill"),
        ]
        #endif
    }

    // A system TabView with more than 5 tabs moves the extras into a "More"
    // navigation stack (with its own back button) even when the bar is hidden. So
    // the last two tabs (MWR and Ops; Sign-Ups and Recipes) share one outer slot and live in a small inner
    // TabView. Neither TabView exceeds 5, every tab keeps its normal appear/disappear
    // behavior and state, and AppTabBar drives both through `selection`.
    private static let groupSlot = 99
    #if JUSTICE_LEAGUE
    private static let innerTabs: Set<Int> = [6, 5]
    @State private var lastInnerTab = 6
    #else
    private static let innerTabs: Set<Int> = [9, 8]
    @State private var lastInnerTab = 9
    #endif

    private var outerSelection: Binding<Int> {
        Binding(
            get: { Self.innerTabs.contains(selection) ? Self.groupSlot : selection },
            set: { selection = ($0 == Self.groupSlot) ? lastInnerTab : $0 }
        )
    }
    private var innerSelection: Binding<Int> {
        Binding(
            get: { Self.innerTabs.contains(selection) ? selection : lastInnerTab },
            set: { lastInnerTab = $0; selection = $0 }
        )
    }

    var body: some View {
        // The system tab bar is hidden on every tab (it can only show 5 on iPhone);
        // AppTabBar below shows all six.
        TabView(selection: outerSelection) {
            ChatView(onOpenIntel: { selection = 0 },
                     onOpenOps: { eventId in selection = 5; pendingOpsEvent = eventId },
                     onOpenSports: { selection = 6 },   // Intel/MWR cards only occur in Justice League
                     onOpenRecipe: { recipeId in selection = 8; pendingRecipe = recipeId },   // Better Half only
                     onOpenSignup: { sheetId in selection = 9; pendingSignup = sheetId })
                .tag(4)
                .toolbar(.hidden, for: .tabBar)

            MemoView()
                .tag(2)
                .toolbar(.hidden, for: .tabBar)

            BibleView()
                .tag(7)
                .toolbar(.hidden, for: .tabBar)

            #if JUSTICE_LEAGUE
            TodayView()
                .tag(0)
                .toolbar(.hidden, for: .tabBar)

            TabView(selection: innerSelection) {
                SportsView()
                    .tag(6)
                    .toolbar(.hidden, for: .tabBar)

                CalendarView(openEvent: $pendingOpsEvent)
                    .tag(5)
                    .toolbar(.hidden, for: .tabBar)
            }
            .tag(Self.groupSlot)
            .toolbar(.hidden, for: .tabBar)
            #else
            CalendarView(openEvent: $pendingOpsEvent)
                .tag(5)
                .toolbar(.hidden, for: .tabBar)

            TabView(selection: innerSelection) {
                SignupsView(openSheet: $pendingSignup,
                            onOpenEvent: { eventId in selection = 5; pendingOpsEvent = eventId })
                    .tag(9)
                    .toolbar(.hidden, for: .tabBar)

                KitchenView(openRecipe: $pendingRecipe)
                    .tag(8)
                    .toolbar(.hidden, for: .tabBar)
            }
            .tag(Self.groupSlot)
            .toolbar(.hidden, for: .tabBar)
            #endif
        }
        .onChange(of: selection) { _, tab in
            if Self.innerTabs.contains(tab) { lastInnerTab = tab }
        }
        // The bar floats over the tabs; each tab reserves its measured height as
        // bottom safe area via `.reservesTabBar()` (see below).
        .onChange(of: keyboard.isVisible) { _, up in TabBarMetrics.shared.keyboardUp = up }
        .overlay(alignment: .bottom) {
            if !keyboard.isVisible {
                VStack(spacing: 8) {
                    #if !JUSTICE_LEAGUE
                    AddPhotoPrompt()         // until she has a photo or closes it
                    #endif
                    NowPlayingBar()          // Bible Recap podcast, while one is loaded
                    AppTabBar(items: tabItems, selection: $selection)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { TabBarMetrics.shared.barHeight = $0 }
            }
        }
        .sheet(isPresented: Binding(get: { RecapAudioPlayer.shared.showPlayer },
                                    set: { RecapAudioPlayer.shared.showPlayer = $0 })) {
            RecapPlayerView()
                .presentationDetents([.fraction(0.7), .large])
                .presentationDragIndicator(.hidden)
        }
        .task { await app.refreshMember() }
        .task { await app.refreshBadges() }
        .task { await watchChatBadge() }
        .task { await watchEventBadge() }
        #if JUSTICE_LEAGUE
        .task { await watchTriviaBadge() }
        .task { await ClownStore.shared.start() }
        #endif
        .task { await watchReconnect() }
        // Track whether Comms is actively on-screen so an incoming Comms push isn't
        // a redundant banner on top of the message already appearing in the chat.
        .onAppear { AppFocus.isViewingComms = (scenePhase == .active && selection == 4) }
        // A tapped push may want to open a specific tab (handled on launch + live).
        .onAppear { applyPushRoute(pushRouter.pendingRoute) }
        .onChange(of: pushRouter.pendingRoute) { _, route in applyPushRoute(route) }
        // Opening a tab clears that section's badge.
        .onChange(of: selection) { _, tab in
            AppFocus.isViewingComms = (scenePhase == .active && tab == 4)
            Task { await markRead(for: tab) }
        }
        // Returning to the app: refresh the auth token first (so nothing loads
        // against a stale session), then re-sync badges and clear the tab in view.
        .onChange(of: scenePhase) { _, phase in
            AppFocus.isViewingComms = (phase == .active && selection == 4)
            guard phase == .active else { return }
            Task {
                await app.onForeground(); await app.refreshBadges(); await markRead(for: selection)
                if let me = app.currentMember?.id { await PlanReminders.refresh(me: me) }
            }
        }
        .task { if let me = app.currentMember?.id { await PlanReminders.refresh(me: me) } }
        #if DEBUG
        .onAppear {
            if let t = ProcessInfo.processInfo.environment["START_TAB"], let i = Int(t) { selection = i }
        }
        #endif
    }

    private func markRead(for tab: Int) async {
        switch tab {
        case 4: await app.markChatRead()
        case 5: await app.markEventsRead()
        case 0: await app.markTriviaRead()
        default: break
        }
    }

    // Map a tapped-push route to its tab, then consume it.
    private func applyPushRoute(_ route: String?) {
        guard let route else { return }
        // "ops:<event id>" opens that event (trip updates).
        if route.hasPrefix("ops:"), let id = UUID(uuidString: String(route.dropFirst(4))) {
            selection = 5; pendingOpsEvent = id
            pushRouter.pendingRoute = nil
            return
        }
        switch route {
        #if JUSTICE_LEAGUE
        case "mwr":      selection = 6
        case "intel":    selection = 0
        #else
        case "kitchen":  selection = 8
        case "signups":  selection = 9
        #endif
        case "ops":      selection = 5
        case "comms":    selection = 4
        case "memo":     selection = 2
        case "bible":    selection = 7
        default: break
        }
        pushRouter.pendingRoute = nil
    }

    // Any inserts missed while the realtime socket was down would leave the badges
    // undercounting, so recompute them from the server whenever it reconnects.
    private func watchReconnect() async {
        var seenConnected = false
        for await status in SupabaseManager.client.realtimeV2.statusChange {
            if case .connected = status {
                if seenConnected { await app.refreshBadges() }
                seenConnected = true
            }
        }
    }

    // Keep the unread badge live even when the Comms tab isn't open.
    private func watchChatBadge() async {
        let client = SupabaseManager.client
        let channel = client.channel("badge:messages")
        let inserts = channel.postgresChange(InsertAction.self, schema: "public", table: "messages")
        try? await channel.subscribeWithError()
        for await change in inserts {
            guard let row = try? change.decodeRecord(as: RealtimeMessageRow.self, decoder: JSONDecoder())
            else { continue }
            // Ignore my own messages and anything while I'm reading the channel.
            if row.member_id != app.currentMember?.id && selection != 4 {
                app.chatUnread += 1
            }
        }
    }

    // Light the Ops badge when someone else adds an event.
    private func watchEventBadge() async {
        let channel = SupabaseManager.client.channel("badge:events")
        let inserts = channel.postgresChange(InsertAction.self, schema: "public", table: "events")
        try? await channel.subscribeWithError()
        for await change in inserts {
            guard let row = try? change.decodeRecord(as: RealtimeCreatedByRow.self, decoder: JSONDecoder())
            else { continue }
            if row.created_by != app.currentMember?.id && selection != 5 {
                app.eventsUnread += 1
            }
        }
    }

    // Light the Intel badge when the master posts a new question.
    private func watchTriviaBadge() async {
        let channel = SupabaseManager.client.channel("badge:trivia")
        let inserts = channel.postgresChange(InsertAction.self, schema: "public", table: "trivia_questions")
        try? await channel.subscribeWithError()
        for await change in inserts {
            guard let row = try? change.decodeRecord(as: RealtimeCreatedByRow.self, decoder: JSONDecoder())
            else { continue }
            if row.created_by != app.currentMember?.id && selection != 0 {
                app.triviaUnread += 1
            }
        }
    }
}

// Minimal realtime row shape: just enough to skip the current member's own inserts.
struct RealtimeCreatedByRow: Decodable { let created_by: UUID? }

struct ProfileView: View {
    @Environment(AppState.self) private var app
    @State private var showEdit = false
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var deleteError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                VStack(spacing: 24) {
                    AppWordmark(size: 34, tagline: Copy.profileTagline)
                        .padding(.top, 16)

                    if let m = app.currentMember {
                        FieldPanel {
                            HStack(spacing: 14) {
                                #if JUSTICE_LEAGUE
                                LabeledAvatar(avatarId: m.avatar, size: 64, nameSize: 12, memberId: m.id)
                                #else
                                ProfilePhotoButton()
                                #endif
                                VStack(alignment: .leading, spacing: 6) {
                                    StencilTitle(m.displayName, size: 20, solid: true)
                                    Text(PhoneUtil.pretty(m.phone))
                                        .font(Theme.label(15))
                                        .foregroundStyle(.black)
                                    if m.isAdmin || m.isTriviaMaster || m.isBookie {
                                        HStack(spacing: 5) {
                                            if m.isAdmin { RoleTag(text: "ADMIN") }
                                            if m.isTriviaMaster { RoleTag(text: "TRIVIA") }
                                            if m.isBookie { RoleTag(text: "BOOKIE") }
                                        }
                                        .lineLimit(1).minimumScaleFactor(0.6)
                                        .padding(.top, 2)
                                    }
                                }
                                Spacer()
                                Button { showEdit = true } label: {
                                    Image(systemName: "pencil")
                                        .font(.system(size: 20, weight: .bold))
                                        .foregroundStyle(.black)
                                }
                                .accessibilityLabel("Edit profile")
                            }
                        }
                    }

                    // Special Forces (the roster / admin screen) — moved here from the
                    // tab bar, which now holds the Memo tab.
                    NavigationLink {
                        AdminView()
                    } label: {
                        FieldPanel {
                            HStack(spacing: 14) {
                                Image(systemName: "person.3.fill")
                                    .font(.system(size: 20, weight: .bold)).foregroundStyle(Theme.accent)
                                Text(Copy.rosterTitle).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                                Spacer()
                                Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(.black)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    // Admin maintenance for the Bible tab (re-link audio / videos).
                    if app.currentMember?.isAdmin == true {
                        BibleRecapAdminPanel()
                    }

                    // Required by App Review: the privacy policy and account deletion
                    // must be reachable inside the app.
                    VStack(spacing: 14) {
                        Link(destination: Config.privacyURL) {
                            Text("Privacy Policy")
                                .font(Theme.label(15, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                        }
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Text("Delete Account")
                                .font(Theme.label(15, weight: .semibold))
                                .foregroundStyle(Theme.warning)
                        }
                        .disabled(deleting)
                    }
                    .padding(.top, 8)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
                }
                .scrollBounceBehavior(.basedOnSize)
                // Sign Out stays at the bottom of the screen; the content above scrolls
                // if it doesn't fit (the admin panel makes it taller).
                .safeAreaInset(edge: .bottom) {
                    Button("SIGN OUT") { Task { await app.signOut() } }
                        .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 30)
                        .background(Theme.background)
                }
            }
            .sheet(isPresented: $showEdit) { EditProfileView().flyUpSheet() }
            #if DEBUG
            .task {   // Dev shortcut: OPEN_PROFILE + EDIT_PROFILE opens Edit Profile.
                if ProcessInfo.processInfo.environment["EDIT_PROFILE"] != nil {
                    try? await Task.sleep(for: .milliseconds(700)); showEdit = true
                }
            }
            #endif
            .alert("Delete Account?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { Task { await deleteAccount() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes your account and removes you from the group, including your messages, picks, RSVPs and reading progress. It can't be undone. An admin can add you back later.")
            }
            .alert("Couldn't Delete Account", isPresented: Binding(get: { deleteError != nil },
                                                                   set: { if !$0 { deleteError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleteError ?? "")
            }
            .navigationBarTitleDisplayMode(.inline)
            // Swipe down to dismiss (no Done button), matching the app's other modals.
            // Re-fetch so the profile reflects the latest data (e.g. an avatar
            // assigned outside this session) instead of the cached login snapshot.
            .task { await app.refreshMember() }
        }
    }
}

extension ProfileView {
    fileprivate func deleteAccount() async {
        deleting = true
        defer { deleting = false }
        do {
            try await app.deleteAccount()
        } catch AppState.DeleteAccountError.lastAdmin {
            deleteError = "You're the group's only admin. Make another member an admin in \(Copy.rosterTitle) first."
        } catch {
            deleteError = "Something went wrong. Check your connection and try again."
        }
    }
}

// Top-left profile button — the member's own avatar (clown-aware); opens their
// profile as a sheet. Replaces the old "Me" tab.
struct ProfileAvatarButton: View {
    @Environment(AppState.self) private var app
    @State private var show = false
    #if DEBUG
    @MainActor private static var debugOpened = false
    #endif
    var body: some View {
        // The glass chip is removed at the toolbar level (BareToolbarItem); a plain
        // button keeps the avatar sitting on the bar with a soft raised shadow.
        Button { show = true } label: {
            AvatarBadge(avatar: Avatars.find(app.currentMember?.avatar), size: 32,
                        memberId: app.currentMember?.id)
                .shadow(color: Theme.ink.opacity(0.28), radius: 2, x: 0, y: 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Your profile")
        .sheet(isPresented: $show) { ProfileView().flyUpSheet() }
        #if DEBUG
        .task {   // Dev shortcut: OPEN_PROFILE opens the profile once per launch (not on every tab)
            if ProcessInfo.processInfo.environment["OPEN_PROFILE"] != nil, !Self.debugOpened {
                Self.debugOpened = true
                try? await Task.sleep(for: .seconds(2)); show = true
            }
        }
        #endif
    }
}

// Lets a member edit their own name + phone.
struct EditProfileView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var phoneText = ""
    @State private var working = false
    @State private var errorText: String?
    @State private var showAvatar = false
    @State private var venmoText = ""
    @AppStorage(PlanReminders.settingKey) private var planReminders = true
    @FocusState private var focus: MemberField?

    // "@jess-turner" or "jess-turner" → "jess-turner"; nil when empty.
    private var venmoValue: String? {
        let v = venmoText.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "@")).trimmed
        return v.isEmpty ? nil : v
    }
    private var venmoValid: Bool {
        guard let v = venmoValue else { return true }
        return v.range(of: "^[A-Za-z0-9_-]{5,30}$", options: .regularExpression) != nil
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 12) {
                                fieldLabel("NAME")
                                inputField($name)
                                    .textContentType(.name).textInputAutocapitalization(.words)
                                    .formField(MemberField.name, focus: $focus, order: MemberField.profileOrder)
                                fieldLabel("PHONE")
                                inputField($phoneText, keyboard: .phonePad)
                                    .textContentType(.telephoneNumber)
                                    .formField(MemberField.phone, focus: $focus, order: MemberField.profileOrder)
                                    .onChange(of: phoneText) { _, v in
                                        let f = PhoneUtil.format(v); if f != v { phoneText = f }
                                    }
                                Divider().overlay(Theme.accentDeep)
                                #if JUSTICE_LEAGUE
                                Button { showAvatar = true } label: {
                                    HStack(spacing: 14) {
                                        AvatarBadge(avatar: Avatars.find(app.currentMember?.avatar), size: 56, memberId: app.currentMember?.id)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(Avatars.find(app.currentMember?.avatar)?.name ?? "Choose Avatar")
                                                .font(Theme.label(16, weight: .bold))
                                                .foregroundStyle(.black)
                                            Text("Tap to change your \(Copy.avatarNoun)")
                                                .font(Theme.label(12))
                                                .foregroundStyle(Theme.textDim)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").foregroundStyle(.black)
                                    }
                                }
                                #else
                                ProfilePhotoPickerRow()
                                #endif
                            }
                        }
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 12) {
                                fieldLabel("VENMO")
                                HStack(spacing: 6) {
                                    Text("@").font(Theme.label(17, weight: .semibold)).foregroundStyle(Theme.textDim)
                                    inputField($venmoText)
                                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                                        .textContentType(.username)
                                        .formField(MemberField.venmo, focus: $focus, order: MemberField.profileOrder)
                                }
                                Text(venmoValid ? "Optional. Lets the group pay you back for shared costs with one tap."
                                                : "Venmo usernames are 5 to 30 letters, numbers, dashes or underscores.")
                                    .font(Theme.label(12)).foregroundStyle(venmoValid ? Theme.textDim : Theme.warning)
                            }
                        }
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 12) {
                                Toggle(isOn: $planReminders) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Plan Reminders").font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                                        Text("Before your flights, check-ins and reservations")
                                            .font(Theme.label(12)).foregroundStyle(Theme.textDim)
                                    }
                                }
                                .tint(Theme.accent)
                                .onChange(of: planReminders) { _, _ in
                                    if let id = app.currentMember?.id { Task { await PlanReminders.refresh(me: id) } }
                                }
                            }
                        }
                        if let e = errorText {
                            Text(e).font(Theme.label(13)).foregroundStyle(Theme.warning)
                        }
                        Button {
                            errorText = nil
                            guard let e164 = PhoneUtil.normalize(phoneText) else {
                                errorText = "Enter a valid 10-digit phone number."; return
                            }
                            guard venmoValid else {
                                errorText = "Check your Venmo username."; focus = .venmo; return
                            }
                            working = true
                            Task {
                                defer { working = false }
                                guard await app.updateMyProfile(name: name.trimmed, phone: e164) else {
                                    errorText = "Couldn't save. Is that phone number already in use?"; return
                                }
                                if venmoValue != app.currentMember?.venmo {
                                    guard await app.setMyVenmo(venmoValue) else {
                                        errorText = "Couldn't save your Venmo username. Try again."; return
                                    }
                                }
                                dismiss()
                            }
                        } label: {
                            if working { ProgressView().tint(.black) } else { Text("SAVE") }
                        }
                        .buttonStyle(ActionButtonStyle())
                        .disabled(working || name.trimmed.isEmpty || phoneText.trimmed.isEmpty || !venmoValid)
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle("Edit Profile", size: 20) }
            }
            .formKeyboardBar($focus, order: MemberField.profileOrder)
            .dismissKeyboardOnTap()
            .onAppear {
                if let m = app.currentMember {
                    name = m.displayName
                    phoneText = PhoneUtil.pretty(m.phone)
                    venmoText = m.venmo ?? ""
                }
            }
            .sheet(isPresented: $showAvatar) { AvatarPickerView().flyUpSheet() }
        }
    }
}

struct RoleTag: View {
    let text: String
    var color: Color = Theme.accent   // kept for call-site compatibility; all pills are cyan
    var body: some View {
        Text(text)
            .font(Theme.label(11, weight: .bold))
            .tracking(1)
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Theme.accent)
            .clipShape(Capsule())
    }
}

// Height of the floating AppTabBar, which every tab leaves room for. A safe area inset
// on the TabView (or on a tab's root) does not pass into a NavigationStack on iOS 27,
// so each tab reserves the room inside its stack with `.reservesTabBar()`.
//
// Kept in a shared object, NOT in the environment: this changes whenever the keyboard
// opens or closes, and an environment change reaches every open sheet, where iOS
// rebuilds a sheet that sits on another sheet. That wiped half-filled forms.
@MainActor
@Observable
final class TabBarMetrics {
    static let shared = TabBarMetrics()
    var barHeight: CGFloat = 0
    var keyboardUp = false
    var inset: CGFloat { keyboardUp ? 0 : barHeight }
}

private struct TabBarInset: ViewModifier {
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: TabBarMetrics.shared.inset).allowsHitTesting(false)
        }
    }
}

extension View {
    /// Keeps scroll content and bottom-pinned controls (like the Comms text box)
    /// above the floating tab bar. Apply to a tab's root, inside its NavigationStack.
    func reservesTabBar() -> some View { modifier(TabBarInset()) }
}
