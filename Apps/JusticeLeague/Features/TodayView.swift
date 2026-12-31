import SwiftUI

struct TodayView: View {
    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = TodayModel()
    @State private var lbModel = LeaderboardModel()
    @State private var selectedDay = CalFmt.central.startOfDay(for: Date())
    @State private var showEditQuestion = false
    @State private var showRestartConfirm = false
    @State private var restarting = false
    @State private var didLoad = false   // gates the first full render so it appears all at once

    private var member: Member? { app.currentMember }
    private var startOfToday: Date { CalFmt.central.startOfDay(for: Date()) }
    private var isToday: Bool { CalFmt.central.isDate(selectedDay, inSameDayAs: startOfToday) }
    private var isPast: Bool { selectedDay < startOfToday }
    // Anyone can page back through history; only the master goes into the future.
    private var canGoForward: Bool {
        selectedDay < startOfToday || member?.isTriviaMaster == true
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header

                        if !didLoad {
                            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 40)
                        } else {
                            // Everything below reveals together once the first load finishes.
                            VStack(alignment: .leading, spacing: 16) {
                                if let m = member {
                                    content(for: m)
                                }
                                if let err = model.errorText {
                                    Text(err).font(Theme.label(13)).foregroundStyle(Theme.action)
                                }
                                Divider().overlay(Theme.line).padding(.vertical, 4)
                                LeaderboardSection(model: lbModel)
                            }
                            .transition(.opacity)
                        }
                    }
                    .padding(20)
                    .animation(.easeOut(duration: 0.25), value: didLoad)
                }
                .refreshable { await refreshAll() }
                .scrollDismissesKeyboard(.immediately)
            }
            .reservesTabBar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle("Daily Intel", size: 20) }
            }
            .dismissKeyboardOnTap()
            .task { await refreshAll() }
            .task { await model.startRealtime() }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await app.onForeground(); await refreshAll() }
            }
            .onChange(of: selectedDay) { _, _ in Task { await reloadDay() } }
            // Leaving Intel resets the view, so returning always lands on today.
            .onDisappear {
                model.stopRealtime()
                selectedDay = CalFmt.central.startOfDay(for: Date())
            }
            .hostsSheets()   // for the memo that comes before posting or answering
            .sheet(isPresented: $showEditQuestion) {
                if let m = member, let q = model.question {
                    EditQuestionView(model: model, member: m,
                                     prompt: q.prompt,
                                     answer: model.answerKey?.correctAnswer ?? "")
                        .flyUpSheet()
                }
            }
            #if DEBUG
            .onAppear {
                if let s = ProcessInfo.processInfo.environment["START_DAY"] {
                    let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "yyyy-MM-dd"
                    if let d = f.date(from: s) { selectedDay = CalFmt.central.startOfDay(for: d) }
                }
            }
            #endif
        }
    }

    private func refreshAll() async {
        model.day = CalFmt.dayKey(selectedDay)
        // Paint instantly from the last-known snapshot (same day), then refresh.
        if model.applyCache() || lbModel.applyCache() { didLoad = true }
        // Load the trivia sections and the leaderboard at the same time.
        if let m = member {
            async let intel: Void = model.load(member: m)
            async let board: Void = lbModel.load()
            _ = await (intel, board)
        } else {
            await lbModel.load()
        }
        didLoad = true
    }

    private func reloadDay() async {
        model.day = CalFmt.dayKey(selectedDay)
        if let m = member { await model.load(member: m) }
    }

    private func shiftDay(_ delta: Int) {
        if let d = CalFmt.central.date(byAdding: .day, value: delta, to: selectedDay) { selectedDay = d }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { shiftDay(-1) } label: {
                Image(systemName: "chevron.left").font(.system(size: 16, weight: .bold)).foregroundStyle(.black)
            }
            Spacer()
            Text(dayLabel.uppercased())
                .font(Theme.label(13, weight: .bold)).tracking(2).foregroundStyle(.black)
                .lineLimit(1).minimumScaleFactor(0.6)
            Spacer()
            Button { shiftDay(1) } label: {
                Image(systemName: "chevron.right").font(.system(size: 16, weight: .bold)).foregroundStyle(.black)
            }
            .disabled(!canGoForward)
            .opacity(canGoForward ? 1 : 0.25)
        }
    }

    private var dayLabel: String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "EEEE, MMMM d, yyyy"
        return f.string(from: selectedDay)   // e.g. "Monday, July 6, 2026"
    }

    @ViewBuilder
    private func content(for m: Member) -> some View {
        if let q = model.question {
            // Question prompt panel — shown to everyone.
            FieldPanel {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        StencilTitle("MISSION BRIEFING", size: 15, solid: true)
                        Spacer()
                        if m.isTriviaMaster {
                            Button { showEditQuestion = true } label: {
                                Image(systemName: "pencil").font(.system(size: 16, weight: .bold)).foregroundStyle(.black)
                            }
                            .accessibilityLabel("Edit question")
                        }
                    }
                    Text(q.prompt)
                        .font(Theme.label(19, weight: .regular))
                        .foregroundStyle(Theme.textPrimary)
                    // The master sees the answer anytime; members only after reveal.
                    if q.revealed || m.isTriviaMaster, let key = model.answerKey {
                        Divider().overlay(Theme.accentDeep)
                        (Text("Answer: ").font(Theme.label(16, weight: .bold)).foregroundColor(.black)
                            + Text(key.correctAnswer).font(Theme.label(16, weight: .regular)).foregroundColor(.black))
                    }
                }
            }

            if m.isTriviaMaster {
                masterSection(q: q, m: m)
            } else {
                memberSection(q: q, m: m)
            }
        } else {
            noQuestionSection(for: m)
        }
    }

    // MARK: - No question yet

    @ViewBuilder
    private func noQuestionSection(for m: Member) -> some View {
        if m.isTriviaMaster {
            PostQuestionForm(model: model, member: m)
        } else {
            FieldPanel {
                VStack(alignment: .leading, spacing: 8) {
                    StencilTitle("STAND BY", size: 18, solid: true)
                    Text(isToday ? "No trivia has been posted yet today. Check back soon, soldier."
                                 : "No trivia was posted for this day.")
                        .font(Theme.label(15, weight: .regular)).foregroundStyle(.black)
                }
            }
        }
    }

    // MARK: - Master

    @ViewBuilder
    private func masterSection(q: TriviaQuestion, m: Member) -> some View {
        // Reveal only applies to the current day; past trivia is always treated
        // as revealed (and never needs to be unrevealed).
        if !q.revealed && !isPast {
            ParticipationPanel(model: model)
            FieldPanel {
                VStack(alignment: .leading, spacing: 12) {
                    Text("You control the reveal. Once you reveal, everyone sees all answers and you grade them.")
                        .font(Theme.label(14, weight: .regular)).foregroundStyle(.black)
                    Button("REVEAL ANSWERS (\(model.answeredCount)/\(model.totalCount))") {
                        Task { await model.reveal(member: m) }
                    }
                    .buttonStyle(ActionButtonStyle())
                }
            }
        } else {
            // Previous days are always locked on arrival; the current day is
            // unlocked. The master can toggle within the session to fix a past
            // day; it re-derives its default each time the day is opened.
            // Escape hatch for an accidental reveal on the current day.
            if isToday {
                Button { Task { await model.unreveal(member: m) } } label: {
                    Text("UNREVEAL ANSWERS")
                }
                .buttonStyle(ActionButtonStyle())
            }

            // Past days always open locked (temporary unlock only). The current
            // day defaults unlocked but the master's lock choice is persisted, so
            // it survives navigating away and back.
            GradingPanel(model: model, member: m,
                         startsLocked: isPast ? true : (q.gradingLocked ?? false),
                         onGraded: { await lbModel.refreshScores() },
                         onLockChange: isPast ? nil : { locked in await model.setGradingLock(locked, member: m) })
                .id(q.id)
        }
        // Escape hatch for a disputed/ambiguous question: wipe today's trivia and
        // start over. Today only.
        if isToday { restartButton(m) }
    }

    private func restartButton(_ m: Member) -> some View {
        Button { showRestartConfirm = true } label: {
            if restarting { ProgressView().tint(.black) } else { Text("RESTART TODAY'S TRIVIA") }
        }
        .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
        .disabled(restarting)
        .confirmationDialog("Restart today's trivia?", isPresented: $showRestartConfirm, titleVisibility: .visible) {
            Button("Restart Trivia", role: .destructive) {
                restarting = true
                Task { _ = await model.restart(member: m); restarting = false }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes the current question, everyone's answers, and the trivia posts in Comms. This can't be undone.")
        }
    }

    // MARK: - Member

    @ViewBuilder
    private func memberSection(q: TriviaQuestion, m: Member) -> some View {
        if q.revealed || isPast {
            ResultsPanel(model: model, member: m)
        } else if let mine = model.myResponse {
            AnsweredPanel(answer: mine.answer, model: model, member: m)
        } else {
            AnswerForm(model: model, member: m)
        }
    }
}

// MARK: - Master: post a new question

struct PostQuestionForm: View {
    let model: TodayModel
    let member: Member
    @State private var prompt = ""
    @State private var answer = ""
    @State private var working = false
    @State private var showMemoGate = false

    var body: some View {
        FieldPanel {
            VStack(alignment: .leading, spacing: 12) {
                StencilTitle("POST TRIVIA", size: 17, solid: true)

                fieldLabel("QUESTION")
                CursorStableTextEditor(text: $prompt, size: 17, weight: .regular)
                    .frame(minHeight: 90)
                    .padding(8).background(Theme.surfaceHi)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))

                fieldLabel("CORRECT ANSWER (only you see this)")
                TextField("", text: $answer)
                    .submitLabel(.done)
                    .padding(10).background(Theme.surfaceHi)
                    .foregroundStyle(Theme.textPrimary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))

                Button {
                    // The master must file today's League Memo before posting the question.
                    if model.myMemo == nil { showMemoGate = true } else { postQuestion() }
                } label: {
                    if working { ProgressView().tint(.black) } else { Text("POST QUESTION") }
                }
                .buttonStyle(ActionButtonStyle())
                .disabled(working || prompt.trimmed.isEmpty || answer.trimmed.isEmpty)
                .opacity(prompt.trimmed.isEmpty || answer.trimmed.isEmpty ? 0.5 : 1)
            }
        }
        .screenSheet(isPresented: $showMemoGate) {
            ArmyMemoComposerSheet(day: model.day, editor: member,
                                  gateMessage: "File your League Memo before you post today's trivia.",
                                  onSubmitted: { postQuestion() })
                .flyUpSheet()
        }
    }

    private func postQuestion() {
        working = true
        Task {
            _ = await model.post(prompt: prompt.trimmed, answer: answer.trimmed, by: member)
            working = false
        }
    }
}

// MARK: - Master: grading after reveal

struct GradingPanel: View {
    let model: TodayModel
    let member: Member
    let onGraded: () async -> Void
    let onLockChange: ((Bool) async -> Void)?   // persist the lock (current day only)
    @State private var expanded: Bool
    @State private var locked: Bool

    init(model: TodayModel, member: Member, startsLocked: Bool,
         onGraded: @escaping () async -> Void, onLockChange: ((Bool) async -> Void)? = nil) {
        self.model = model
        self.member = member
        self.onGraded = onGraded
        self.onLockChange = onLockChange
        _locked = State(initialValue: startsLocked)
        // Unlocked (e.g. a question the master just revealed) opens expanded;
        // locked past days stay collapsed until opened.
        _expanded = State(initialValue: !startsLocked)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Lock (left) and expand/collapse (right) are independent, non-overlapping
            // tap targets so they can't steal each other's taps.
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        locked.toggle()
                        if !locked { expanded = true }   // unlocking opens grading
                    }
                    if let onLockChange { Task { await onLockChange(locked) } }
                } label: {
                    Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                        .font(.system(size: 18, weight: .bold)).foregroundStyle(.black)
                        .padding(6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(locked ? "Unlock grading" : "Lock grading")

                Spacer()
                StencilTitle(locked ? "VIEW RESPONSES" : "GRADE RESPONSES", size: 20)
                Spacer()

                Button { withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() } } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 14, weight: .bold)).foregroundStyle(.black)
                        .padding(6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Collapse responses" : "Expand responses")
            }

            if expanded {
                if model.responses.isEmpty {
                    Text("No one answered today.").font(Theme.label(14)).foregroundStyle(.black)
                }

                ForEach(model.sortedResponses) { r in
                    if locked {
                        HStack(spacing: 12) {
                            LabeledAvatar(avatarId: r.avatar, size: 44, nameSize: 10, memberId: r.memberId)
                            (Text("\(r.name): ").font(Theme.label(16, weight: .semibold)).foregroundColor(.black)
                                + Text(r.answer).font(Theme.label(16, weight: .regular)).foregroundColor(.black))
                            Spacer(minLength: 0)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(answerCardColor(r.isCorrect))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
                    } else {
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 12) {
                                    LabeledAvatar(avatarId: r.avatar, size: 44, nameSize: 10, memberId: r.memberId)
                                    (Text("\(r.name): ").font(Theme.label(16, weight: .semibold)).foregroundColor(.black)
                                        + Text(r.answer).font(Theme.label(16, weight: .regular)).foregroundColor(.black))
                                    Spacer(minLength: 0)
                                }
                                HStack(spacing: 10) {
                                    Button {
                                        Task {
                                            // Tapping the active grade clears it back to ungraded.
                                            if r.isCorrect == true { await model.ungrade(r, member: member) }
                                            else { await model.grade(r, correct: true, member: member) }
                                            await onGraded()
                                        }
                                    } label: { Label("Correct", systemImage: "checkmark") }
                                        .buttonStyle(GradeButtonStyle(active: r.isCorrect == true, color: Avatars.badgeGreen))
                                    Button {
                                        Task {
                                            if r.isCorrect == false { await model.ungrade(r, member: member) }
                                            else { await model.grade(r, correct: false, member: member) }
                                            await onGraded()
                                        }
                                    } label: { Label("Wrong", systemImage: "xmark") }
                                        .buttonStyle(GradeButtonStyle(active: r.isCorrect == false, color: Theme.action))
                                    Spacer(minLength: 0)
                                    // Slap a clown avatar on a way-off answer (or take it back).
                                    let clowned = ClownStore.shared.isClowned(r.memberId)
                                    Button {
                                        Task {
                                            try? await TriviaService.setMemberClowned(r.memberId, clowned: !clowned)
                                            await ClownStore.shared.refresh()
                                            await onGraded()   // refresh the clown tally on the board
                                        }
                                    } label: {
                                        Text("🤡").font(.system(size: 26))
                                            .grayscale(clowned ? 0 : 1).opacity(clowned ? 1 : 0.4)
                                            .padding(6).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(clowned ? "Remove clown from \(r.name)" : "Clown \(r.name)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Member: answer form / answered / results

struct AnswerForm: View {
    let model: TodayModel
    let member: Member
    @State private var answer = ""
    @State private var working = false
    @State private var showMemoGate = false

    var body: some View {
        FieldPanel {
            VStack(alignment: .leading, spacing: 12) {
                StencilTitle("YOUR ANSWER", size: 17, solid: true)
                Text("No one sees your answer until the trivia master reveals.")
                    .font(Theme.label(13, weight: .regular)).foregroundStyle(.black)
                TextField("", text: $answer)
                    .submitLabel(.done)
                    .padding(12).background(Theme.surfaceHi)
                    .foregroundStyle(Theme.textPrimary)
                    .font(Theme.label(18, weight: .medium))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))
                Button {
                    // Must file today's League Memo before locking in an answer.
                    if model.myMemo == nil { showMemoGate = true } else { submitAnswer() }
                } label: {
                    if working { ProgressView().tint(.black) } else { Text("LOCK IN ANSWER") }
                }
                .buttonStyle(ActionButtonStyle())
                .disabled(working || answer.trimmed.isEmpty)
                .opacity(answer.trimmed.isEmpty ? 0.5 : 1)
            }
        }
        .screenSheet(isPresented: $showMemoGate) {
            ArmyMemoComposerSheet(day: model.day, editor: member,
                                  gateMessage: "File your League Memo before you lock in today's trivia answer.",
                                  onSubmitted: { submitAnswer() })
                .flyUpSheet()
        }
    }

    private func submitAnswer() {
        working = true
        Task { _ = await model.submit(answer: answer.trimmed, member: member); working = false }
    }
}

struct AnsweredPanel: View {
    let answer: String
    let model: TodayModel
    let member: Member
    @State private var editing = false
    @State private var draft = ""
    @State private var working = false
    @FocusState private var draftFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FieldPanel {
                VStack(alignment: .leading, spacing: 10) {
                    StencilTitle("ANSWER LOCKED IN", size: 16, solid: true)
                    if editing {
                        TextField("", text: $draft)
                            .focused($draftFocused)
                            .submitLabel(.done)
                            .padding(12).background(Theme.surfaceHi)
                            .foregroundStyle(Theme.textPrimary)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))
                        HStack {
                            Button("SAVE") {
                                working = true
                                Task {
                                    _ = await model.submit(answer: draft.trimmed, member: member)
                                    working = false; editing = false
                                }
                            }.buttonStyle(ActionButtonStyle()).disabled(draft.trimmed.isEmpty)
                            Button("CANCEL") { editing = false }
                                .buttonStyle(ActionButtonStyle(tint: Theme.surfaceHi, fg: .black))
                        }
                    } else {
                        Text(answer).font(Theme.label(19, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                        Text("Waiting for the trivia master to reveal. You can still change it until then.")
                            .font(Theme.label(13, weight: .regular)).foregroundStyle(.black)
                        Button("EDIT ANSWER") {
                            draft = answer; editing = true
                            Task { try? await Task.sleep(for: .milliseconds(80)); draftFocused = true }
                        }
                            .buttonStyle(ActionButtonStyle())
                    }
                }
            }
            ParticipationPanel(model: model)
        }
    }
}

struct ResultsPanel: View {
    let model: TodayModel
    let member: Member
    @State private var showAllAnswers = false

    private var mine: ResponseWithName? { model.responses.first { $0.memberId == member.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let mine {
                (Text("Your Response: ").font(Theme.label(16, weight: .bold)).foregroundColor(.black)
                    + Text(mine.answer).font(Theme.label(16, weight: .regular)).foregroundColor(.black))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(answerCardColor(mine.isCorrect))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
            }
            Button { withAnimation(.easeInOut(duration: 0.2)) { showAllAnswers.toggle() } } label: {
                ZStack {
                    StencilTitle("View Responses", size: 20)
                        .frame(maxWidth: .infinity)
                    HStack {
                        Spacer()
                        Image(systemName: showAllAnswers ? "chevron.up" : "chevron.down")
                            .font(.system(size: 14, weight: .bold)).foregroundStyle(.black)
                    }
                }
            }
            .buttonStyle(.plain)

            if showAllAnswers {
                ForEach(model.sortedResponses) { r in
                    HStack(spacing: 12) {
                        LabeledAvatar(avatarId: r.avatar, size: 44, nameSize: 10, memberId: r.memberId)
                        (Text("\(r.name): ").font(Theme.label(16, weight: .semibold)).foregroundColor(.black)
                            + Text(r.answer).font(Theme.label(16, weight: .regular)).foregroundColor(.black))
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(answerCardColor(r.isCorrect))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
                }
            }
        }
    }
}

// MARK: - Master: edit question / answer

struct EditQuestionView: View {
    let model: TodayModel
    let member: Member
    @Environment(\.dismiss) private var dismiss
    @State private var prompt: String
    @State private var answer: String
    @State private var working = false

    init(model: TodayModel, member: Member, prompt: String, answer: String) {
        self.model = model
        self.member = member
        _prompt = State(initialValue: prompt)
        _answer = State(initialValue: answer)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 12) {
                                fieldLabel("QUESTION")
                                CursorStableTextEditor(text: $prompt, size: 17, weight: .medium)
                                    .frame(minHeight: 140)
                                    .padding(8).background(Theme.surfaceHi)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))
                                fieldLabel("CORRECT ANSWER")
                                inputField($answer)
                                    .submitLabel(.done)
                            }
                        }
                        if let e = model.errorText {
                            Text(e).font(Theme.label(13)).foregroundStyle(Theme.action)
                        }
                        Button {
                            // The master may intentionally blank the question/answer, so
                            // save whatever is in the fields (including empty).
                            working = true
                            Task {
                                if await model.editQuestion(prompt: prompt.trimmed, answer: answer.trimmed, member: member) {
                                    dismiss()
                                }
                                working = false
                            }
                        } label: {
                            if working { ProgressView().tint(.black) } else { Text("SAVE") }
                        }
                        .buttonStyle(ActionButtonStyle())
                        .disabled(working)
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { StencilTitle("Edit Trivia", size: 20) } }
            .dismissKeyboardOnTap()
        }
    }
}

// MARK: - Shared bits

struct ParticipationPanel: View {
    let model: TodayModel
    var body: some View {
        FieldPanel {
            VStack(alignment: .leading, spacing: 8) {
                StencilTitle("ROLL CALL  \(model.answeredCount)/\(model.totalCount)", size: 15, solid: true)
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                    GridItem(.flexible(), alignment: .leading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(model.participation.sorted {
                        $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
                    }) { p in
                        HStack(spacing: 5) {
                            if p.hasAnswered {
                                ZStack {
                                    Circle().fill(Avatars.badgeGreen)
                                    Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                                }
                                .frame(width: 16, height: 16)
                            } else {
                                Image(systemName: "circle").font(.system(size: 15)).foregroundStyle(.black)
                            }
                            Text(p.displayName).font(Theme.label(13, weight: .medium))
                                .foregroundStyle(.black)
                        }
                    }
                }
            }
        }
    }
}

@ViewBuilder
func gradeBadge(_ isCorrect: Bool?) -> some View {
    switch isCorrect {
    case .some(true):  gradePill("CORRECT", Avatars.badgeGreen)
    case .some(false): gradePill("WRONG", Theme.action)
    case .none:        gradePill("UNGRADED", Theme.accent)
    }
}

// Tinted card background for a graded answer — green when correct, red when
// wrong, neutral until graded. Tinted (not solid) so the green avatar and text
// stay readable on top.
func answerCardColor(_ isCorrect: Bool?) -> Color {
    switch isCorrect {
    case .some(true):  return Avatars.badgeGreen.opacity(0.22)
    case .some(false): return Theme.action.opacity(0.18)
    case .none:        return Theme.surface
    }
}

func gradePill(_ text: String, _ color: Color) -> some View {
    Text(text)
        .font(Theme.label(11, weight: .bold)).tracking(1)
        .foregroundStyle(Theme.onPrimary)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(color).clipShape(Capsule())
}

struct GradeButtonStyle: ButtonStyle {
    let active: Bool
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.label(14, weight: .bold))
            .padding(.horizontal, 16).padding(.vertical, 9)
            .frame(maxWidth: .infinity)
            .background(active ? color : Theme.background)
            .foregroundStyle(active ? Theme.onPrimary : .black)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(color.opacity(active ? 1 : 0.4)))
    }
}

func todayLabel() -> String {
    let f = DateFormatter()
    f.timeZone = Config.timeZone
    f.dateFormat = "EEEE, MMMM d"
    return f.string(from: Date())
}
