import SwiftUI

enum PhoneUtil {
    // Mirror of the edge function's normalizer so stored numbers match at login.
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("+") {
            let digits = trimmed.dropFirst().filter(\.isNumber)
            return digits.count >= 8 ? "+" + digits : nil
        }
        let digits = trimmed.filter(\.isNumber)
        if digits.count == 10 { return "+1" + digits }
        if digits.count == 11, digits.hasPrefix("1") { return "+" + digits }
        return nil
    }

    static func pretty(_ e164: String) -> String {
        let d = e164.filter(\.isNumber)
        if d.count == 11, d.hasPrefix("1") {
            let a = d.dropFirst()
            return "(\(a.prefix(3))) \(a.dropFirst(3).prefix(3))-\(a.suffix(4))"
        }
        return e164
    }

    // Progressive live formatting as (XXX) XXX-XXXX. Idempotent.
    static func format(_ raw: String) -> String {
        let digits = String(raw.filter(\.isNumber).prefix(10))
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i == 0 { out += "(" } else if i == 3 { out += ") " } else if i == 6 { out += "-" }
            out.append(ch)
        }
        return out
    }
}

@MainActor
@Observable
final class AdminModel {
    var members: [Member] = []
    var loading = true
    var errorText: String?

    func load() async {
        loading = true
        do { members = try await TriviaService.allMembers() }
        catch { errorText = "Couldn't load the roster." }
        loading = false
    }

    func add(name: String, phone: String, admin: Bool, master: Bool, bookie: Bool) async -> Bool {
        errorText = nil
        guard let e164 = PhoneUtil.normalize(phone) else {
            errorText = "Enter a valid 10-digit phone number."; return false
        }
        do {
            try await TriviaService.addMember(phone: e164, name: name, admin: admin, master: master, bookie: bookie)
            await load()
            return true
        } catch {
            errorText = "Couldn't add member. Is the number already on the roster?"
            return false
        }
    }

    @discardableResult
    func save(_ m: Member) async -> Bool {
        errorText = nil
        do { try await TriviaService.updateMember(m); await load(); return true }
        catch { errorText = "Couldn't save. Is that phone number already in use?"; return false }
    }

    @discardableResult
    func delete(_ m: Member) async -> Bool {
        errorText = nil
        do { try await TriviaService.deleteMember(id: m.id); await load(); return true }
        catch { errorText = "Couldn't delete this member."; return false }
    }
}

struct AdminView: View {
    @Environment(AppState.self) private var app
    @State private var model = AdminModel()
    @State private var showAdd = false

    private var isAdmin: Bool { app.currentMember?.isAdmin == true }

    var body: some View {
        // Pushed within the profile sheet's navigation stack (it used to be its own tab).
        ZStack {
            Theme.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if model.loading {
                        ProgressView().tint(Theme.cyan).frame(maxWidth: .infinity).padding(.top, 40)
                    } else {
                        ForEach(model.members) { m in
                            if isAdmin {
                                NavigationLink { EditMemberView(model: model, member: m) } label: {
                                    MemberRow(member: m, showEdit: true)
                                }
                                .buttonStyle(.plain)
                            } else {
                                MemberRow(member: m, showEdit: false)
                            }
                        }
                    }
                    if let e = model.errorText {
                        Text(e).font(Theme.label(13)).foregroundStyle(Theme.red)
                    }
                    if isAdmin && !model.loading {
                        BibleRecapAdminPanel().padding(.top, 12)
                    }
                }
                .padding(20)
            }
            .refreshable { await model.load() }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { StencilTitle("Special Forces", size: 20) }
            if isAdmin {
                BareToolbarItem(.topBarTrailing) {
                    Button { showAdd = true } label: { BarIcon("person.badge.plus") }
                }
            }
        }
        .sheet(isPresented: $showAdd) { AddMemberView(model: model).flyUpSheet() }
        .task { await model.load() }
    }
}

// Admin maintenance for the Bible tab: re-link every plan day to The Bible Recap's
// latest podcast episode and video (e.g. each January, or if Listen / Watch breaks).
struct BibleRecapAdminPanel: View {
    @State private var working: String?          // "audio" / "videos" while running
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        FieldPanel {
            VStack(alignment: .leading, spacing: 12) {
                Text("BIBLE RECAP")
                    .font(Theme.label(12, weight: .bold)).tracking(1.5)
                    .foregroundStyle(Theme.textDim)
                Text("Re-link each day of the plan to The Bible Recap's latest podcast episodes and videos. Run it each January, or if Listen or Watch stops working for a day.")
                    .font(Theme.label(14, weight: .regular)).foregroundStyle(.black)
                    .fixedSize(horizontal: false, vertical: true)

                Button { run("audio") } label: {
                    if working == "audio" { ProgressView().tint(.black) } else { Text("REFRESH PODCAST AUDIO") }
                }
                .buttonStyle(JoeButtonStyle())
                .disabled(working != nil)

                Button { run("videos") } label: {
                    if working == "videos" { ProgressView().tint(.black) } else { Text("REFRESH VIDEOS") }
                }
                .buttonStyle(JoeButtonStyle())
                .disabled(working != nil)

                if let message {
                    Text(message)
                        .font(Theme.label(13, weight: .bold))
                        .foregroundStyle(failed ? Theme.red : Avatars.badgeGreen)
                }
            }
        }
    }

    private func run(_ what: String) {
        working = what
        message = nil
        Task {
            do {
                let r = what == "audio" ? try await BibleService.refreshRecapAudio()
                                        : try await BibleService.refreshRecapVideos()
                if let n = r.stored, r.error == nil {
                    failed = n < 365
                    message = (what == "audio" ? "Podcast audio" : "Videos") + ": \(n) of 365 days linked."
                } else {
                    failed = true
                    message = "Couldn't refresh. Try again."
                }
            } catch {
                failed = true
                message = "Couldn't refresh. Check your connection and try again."
            }
            working = nil
        }
    }
}

struct MemberRow: View {
    @Environment(\.openURL) private var openURL
    let member: Member
    var showEdit: Bool = true
    var body: some View {
        FieldPanel {
            HStack(spacing: 12) {
                LabeledAvatar(avatarId: member.avatar, size: 44, nameSize: 10, memberId: member.id)
                VStack(alignment: .leading, spacing: 4) {
                    Text(member.displayName).font(Theme.label(17, weight: .bold))
                        .foregroundStyle(.black)
                    Button {
                        if let url = URL(string: "sms:\(member.phone)") { openURL(url) }
                    } label: {
                        Text(PhoneUtil.pretty(member.phone)).font(Theme.label(13)).foregroundStyle(Theme.cyan)
                    }
                    .buttonStyle(.plain)
                    HStack(spacing: 6) {
                        if member.isAdmin { RoleTag(text: "ADMIN", color: Theme.red) }
                        if member.isTriviaMaster { RoleTag(text: "TRIVIA", color: Theme.cyan) }
                        if member.isBookie { RoleTag(text: "BOOKIE", color: Theme.cyan) }
                        if !member.isActive { RoleTag(text: "INACTIVE", color: Theme.surfaceHi) }
                    }
                }
                Spacer()
                if showEdit {
                    Image(systemName: "pencil").font(.system(size: 18, weight: .bold)).foregroundStyle(.black)
                }
            }
        }
    }
}

struct AddMemberView: View {
    let model: AdminModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var phone = ""
    @State private var admin = false
    @State private var master = false
    @State private var bookie = false
    @State private var working = false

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
                                fieldLabel("PHONE")
                                inputField($phone, keyboard: .phonePad)
                                    .onChange(of: phone) { _, v in
                                        let f = PhoneUtil.format(v); if f != v { phone = f }
                                    }
                                Toggle("Admin", isOn: $admin).tint(Theme.cyan)
                                    .font(Theme.label(15)).foregroundStyle(Theme.textPrimary)
                                Toggle("Trivia Master", isOn: $master).tint(Theme.cyan)
                                    .font(Theme.label(15)).foregroundStyle(Theme.textPrimary)
                                Toggle("Bookie", isOn: $bookie).tint(Theme.cyan)
                                    .font(Theme.label(15)).foregroundStyle(Theme.textPrimary)
                            }
                        }
                        if let e = model.errorText {
                            Text(e).font(Theme.label(13)).foregroundStyle(Theme.red)
                        }
                        Button {
                            working = true
                            Task {
                                if await model.add(name: name.trimmed, phone: phone, admin: admin, master: master, bookie: bookie) {
                                    dismiss()
                                }
                                working = false
                            }
                        } label: {
                            if working { ProgressView().tint(.black) } else { Text("ADD TO ROSTER") }
                        }
                        .buttonStyle(JoeButtonStyle())
                        .disabled(working || name.trimmed.isEmpty || phone.trimmed.isEmpty)
                        .opacity(name.trimmed.isEmpty || phone.trimmed.isEmpty ? 0.5 : 1)
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.immediately)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle("New Recruit", size: 20) }
            }
            .dismissKeyboardOnTap()
        }
    }
}

struct EditMemberView: View {
    let model: AdminModel
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var app
    @State var member: Member
    @State private var phoneText = ""
    @State private var working = false
    @State private var errorText: String?
    @State private var confirmDelete = false

    private var isSelf: Bool { member.id == app.currentMember?.id }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 16) {
                    FieldPanel {
                        VStack(alignment: .leading, spacing: 12) {
                            fieldLabel("NAME")
                            inputField($member.displayName)
                            fieldLabel("PHONE")
                            inputField($phoneText, keyboard: .phonePad)
                                .onChange(of: phoneText) { _, v in
                                    let f = PhoneUtil.format(v); if f != v { phoneText = f }
                                }
                            Divider().overlay(Theme.oliveDrab)
                            Toggle("Admin", isOn: $member.isAdmin).tint(Theme.cyan)
                                .font(Theme.label(15)).foregroundStyle(Theme.textPrimary)
                            Toggle("Trivia Master", isOn: $member.isTriviaMaster).tint(Theme.cyan)
                                .font(Theme.label(15)).foregroundStyle(Theme.textPrimary)
                            Toggle("Bookie", isOn: $member.isBookie).tint(Theme.cyan)
                                .font(Theme.label(15)).foregroundStyle(Theme.textPrimary)
                        }
                    }

                    if let e = errorText {
                        Text(e).font(Theme.label(13)).foregroundStyle(Theme.red)
                    }

                    Button {
                        errorText = nil
                        guard let e164 = PhoneUtil.normalize(phoneText) else {
                            errorText = "Enter a valid 10-digit phone number."; return
                        }
                        member.phone = e164
                        working = true
                        Task {
                            if await model.save(member) {
                                // Editing yourself must refresh the cached member the Me screen shows.
                                if isSelf { await app.refreshMember() }
                                dismiss()
                            } else { errorText = model.errorText }
                            working = false
                        }
                    } label: {
                        if working { ProgressView().tint(.black) } else { Text("SAVE CHANGES") }
                    }
                    .buttonStyle(JoeButtonStyle())
                    .disabled(working || member.displayName.trimmed.isEmpty || phoneText.trimmed.isEmpty)

                    if !isSelf {
                        Button("DELETE MEMBER") { confirmDelete = true }
                            .buttonStyle(JoeButtonStyle(tint: Theme.red, fg: Theme.onPrimary))
                            .disabled(working)
                    }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { StencilTitle("Edit Soldier", size: 20) } }
        .dismissKeyboardOnTap()
        .onAppear { phoneText = PhoneUtil.pretty(member.phone) }
        .alert("Delete \(member.displayName)?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                working = true
                Task {
                    if await model.delete(member) { dismiss() }
                    else { errorText = model.errorText }
                    working = false
                }
            }
        } message: {
            Text("This removes them from the roster and deletes their trivia answers. This can't be undone.")
        }
    }
}

// Shared styled text field.
func inputField(_ text: Binding<String>, keyboard: UIKeyboardType = .default) -> some View {
    TextField("", text: text)
        .keyboardType(keyboard)
        .padding(12).background(Theme.surfaceHi)
        .foregroundStyle(Theme.textPrimary)
        .font(Theme.label(17, weight: .medium))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))
}
