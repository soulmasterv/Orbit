import SwiftUI

struct StudentsView: View {
    @ObservedObject var api: ServerAPI
    @StateObject private var store: StudentsStore
    @EnvironmentObject private var mobile: MobileStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var search = ""
    private let embedded: Bool
    @State private var refreshOwner = UUID()
    @State private var showingAddContact = false
    @State private var newPhone = ""
    @State private var newName = ""
    @State private var addingContact = false
    @State private var addError: String?
    @Environment(\.orbitNavigation) private var navigation
    @State private var localAnchor: String?
    private var scrollAnchor: Binding<String?> {
        Binding(get: { navigation?.anchor(for: "school-directory") ?? localAnchor }, set: { value in
            if let value { localAnchor = value; navigation?.remember(value, for: "school-directory") }
        })
    }

    init(api: ServerAPI, store: StudentsStore? = nil, embedded: Bool = false) {
        self.embedded = embedded
        self.api = api
        _store = StateObject(wrappedValue: store ?? StudentsStore(api: api))
    }

    private var refreshEnabled: Bool { visible && scenePhase == .active && api.accessAllowed }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                directoryHeader.padding(.horizontal, 16).padding(.bottom, 14)
                if let error = store.error {
                    Panel {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(error, systemImage: "exclamationmark.circle")
                                .font(.subheadline).foregroundStyle(.orange)
                            if store.snapshot != nil { Text("Showing the last successful list.").font(.caption).foregroundStyle(.secondary) }
                            NavigationLink("Connection settings") { StudentsSettingsView(api: api) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let actionError = store.actionError {
                    Label(actionError, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                }
                if let notice = store.actionNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                if store.loading && store.snapshot == nil {
                    ProgressView("Loading students…").frame(maxWidth: .infinity).padding(.vertical, 32)
                } else if let snapshot = store.snapshot {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        directory(snapshot, at: .now)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(StudentAppearance())
        .scrollPosition(id: scrollAnchor, anchor: .top)
        .navigationDestination(for: SchoolStudentRoute.self) { route in
            StudentDetailView(api: api, store: store, phone: route.phone)
        }
        .navigationTitle(embedded ? "Orbit" : "Contacts").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    NavigationLink("General settings") { StudentBotConfigView(api: api, phone: nil) }
                    NavigationLink("Student tools") { MobileHubView(api: api) }
                    NavigationLink("Feedback") { MobileFeedbackView(api: api, selectedID: nil) }
                    NavigationLink("Recent events") { MobileEventsView(api: api) }
                } label: { Image(systemName: "slider.horizontal.3").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("AI settings and tools")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    newPhone = ""; newName = ""; addError = nil; showingAddContact = true
                } label: {
                    Image(systemName: "plus").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Add contact")
                .disabled(!api.accessAllowed || addingContact)
            }
        }
        .sheet(isPresented: $showingAddContact) {
            NavigationStack {
                Form {
                    Section("New contact") {
                        TextField("Name", text: $newName)
                        OrbitPhoneNumberField(prompt: "Phone — 01xxxxxxxxx", text: $newPhone, canPick: api.accessAllowed && !addingContact)
                    }
                    if let addError { Section { Text(addError).foregroundStyle(.orange) } }
                }
                .navigationTitle("Add contact")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showingAddContact = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(addingContact ? "Adding…" : "Add") { Task { await addContact() } }
                            .disabled(addingContact || newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ClasseraPhone.normalized(newPhone) == nil)
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .onAppear { store.claimVisibility(refreshOwner); visible = true }
        .onDisappear { visible = false; store.suspend(owner: refreshOwner, preserveVerification: api.accessAllowed || api.retainsReadSnapshots) }
        .task(id: "\(refreshEnabled)|\(api.latestReportsContext)") {
            guard refreshEnabled else { store.suspend(owner: refreshOwner, clear: !api.accessAllowed && !api.retainsReadSnapshots, preserveVerification: api.accessAllowed || api.retainsReadSnapshots); return }
            await store.refreshIfNeeded()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard refreshEnabled && !Task.isCancelled else { return }
                await store.refresh()
            }
        }
        .refreshable { if refreshEnabled { await store.refresh() } }
    }

    @MainActor
    private func addContact() async {
        guard !addingContact, let phone = ClasseraPhone.normalized(newPhone), api.accessAllowed else { return }
        addingContact = true; addError = nil
        defer { addingContact = false }
        do {
            _ = try await api.createClasseraProfile(phone: phone, name: newName.trimmingCharacters(in: .whitespacesAndNewlines))
            showingAddContact = false
            await store.refresh()
        } catch {
            addError = error.localizedDescription
        }
    }

    private var directoryHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudentSearchField(text: $search)
            if mobile.state?.outbox != nil {
                NavigationLink { MessageOutboxView() } label: { Label("Check last message", systemImage: "tray") }
                    .font(.caption.weight(.medium))
            }
            SnapshotStamp(date: store.snapshot?.receivedAt, failed: store.error != nil)
        }.frame(maxWidth: .infinity, alignment: .leading)
         .accessibilityIdentifier("students.header")
    }

    private func directory(_ snapshot: StudentsSnapshot, at now: ContinuousClock.Instant) -> some View {
        let rows = StudentsDirectory.filtered(snapshot, search: search, filter: .all, grade: "", at: now)
        let open = snapshot.students.filter { snapshot.isWindowOpen(for: $0, at: now) }.count
        return VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { resultCount(rows.count, total: snapshot.students.count); Spacer(); Text("\(open) window open").font(.caption).foregroundStyle(.secondary) }
                VStack(alignment: .leading, spacing: 4) { resultCount(rows.count, total: snapshot.students.count); Text("\(open) window open").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 16).padding(.bottom, 12)
            if rows.isEmpty {
                ContentUnavailableView(snapshot.students.isEmpty ? "No students yet" : "No matching students",
                    systemImage: "person.3",
                    description: Text(snapshot.students.isEmpty ? "Profiles appear after students contact the bot." : "Try another name or number."))
                    .frame(maxWidth: .infinity).padding(.vertical, 20)
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, student in
                NavigationLink(value: SchoolStudentRoute(phone: student.phone)) {
                    StudentDirectoryCard(snapshot: snapshot, student: student, now: now,
                        alternate: !index.isMultiple(of: 2), verified: store.error == nil)
                }.buttonStyle(.plain).id(student.phone)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).scrollTargetLayout()
    }

    private func resultCount(_ count: Int, total: Int) -> some View {
        Text(count == total ? StudentsDirectory.countLabel(count) : "\(count) of \(StudentsDirectory.countLabel(total))")
            .font(.subheadline.weight(.semibold))
    }
}

struct StudentDirectoryCard: View {
    let snapshot: StudentsSnapshot
    let student: Student
    let now: ContinuousClock.Instant
    var alternate = false
    var verified = true
    var body: some View {
        StudentCompactRow(name: student.displayName, phone: student.phone,
            chips: [student.state == "active" ? student.gradeLabel : student.stateLabel],
            status: student.activityStatus,
            note: verified ? snapshot.windowLabel(for: student, at: now) : "Window unknown · Refresh failed",
            noteColor: !verified || snapshot.windowState(for: student, at: now) == .unknown ? .orange : StudentPalette.secondary,
            alternate: alternate)
    }
}

private struct StudentWindowStatus: View {
    let snapshot: StudentsSnapshot
    let student: Student
    let now: ContinuousClock.Instant
    var verified = true
    private var state: WhatsAppWindowState { verified ? snapshot.windowState(for: student, at: now) : .unknown }
    private var open: Bool { state.isOpen }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(state == .unknown ? Color.orange : open ? StudentPalette.accent : Color.gray).frame(width: 7, height: 7)
            Text(verified ? snapshot.windowLabel(for: student, at: now) : "Window unknown")
                .font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(open ? "Window open, \(snapshot.countdown(for: student, at: now)) remaining" :
            state == .unknown ? "Window unknown" : "Window closed")
    }
}

struct StudentDetailView: View {
    @ObservedObject var api: ServerAPI
    @ObservedObject var store: StudentsStore
    let phone: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var refreshOwner = UUID()
    @State private var pending: StudentManagementAction?
    @Environment(\.orbitNavigation) private var navigation
    @State private var localAnchor: String?
    private var scrollAnchor: Binding<String?> {
        let key = "school-detail-" + phone
        return Binding(get: { navigation?.anchor(for: key) ?? localAnchor }, set: { value in
            if let value { localAnchor = value; navigation?.remember(value, for: key) }
        })
    }
    private var refreshEnabled: Bool { visible && scenePhase == .active && api.accessAllowed }

    var body: some View {
        Form {
            if let snapshot = store.snapshot, let student = snapshot.students.first(where: { $0.phone == phone }) {
                Section("Student") {
                    LabeledContent("Name", value: student.displayName)
                    LabeledContent("Phone", value: student.phone).textSelection(.enabled)
                    LabeledContent("Onboarding", value: student.stateLabel)
                    if student.state == "active" {
                        LabeledContent("Grade", value: student.displayGrade)
                    } else {
                        LabeledContent("State", value: student.stateLabel)
                    }
                }.id("student")
                Section("Activity") {
                    LabeledContent("First seen", value: timestamp(student.firstSeenDate))
                    LabeledContent("Last message", value: timestamp(student.lastInboundDate))
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        HStack {
                            Text("Messaging window")
                            Spacer()
                            StudentWindowStatus(snapshot: snapshot, student: student, now: ContinuousClock.now, verified: store.error == nil)
                        }
                    }
                    if store.loading { ProgressView("Checking window status…").font(.caption) }
                    Button("Refresh window status") { Task { await store.refresh() } }
                        .disabled(store.loading || store.mutationBusy || !api.accessAllowed)
                }.id("activity")
                Section("Bot reply activity") {
                    StudentActivityBadge(status: student.activityStatus)
                    Text("Suspend pauses outgoing messages from the school assistant until Resume. Your profile and onboarding remain. Messages already submitted to WhatsApp cannot be recalled. Classera has separate controls.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let reason = store.managementUnavailableReason(for: student) {
                        Text(reason).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(actions(for: student.activityStatus)) { action in
                        Button(action.title, role: action == .remove || action == .block ? .destructive : nil) {
                            pending = action
                        }.disabled(store.managementUnavailableReason(for: student) != nil)
                    }
                }.id("reply-access")
                Section("Bot configuration") {
                    NavigationLink {
                        StudentBotConfigView(api: api, phone: phone)
                    } label: {
                        Label("Bot Config", systemImage: "slider.horizontal.3")
                    }
                    .disabled(store.mutationBusy || !api.accessAllowed)
                }.id("bot-config")
                Section("Subjects") {
                    NavigationLink { SubjectEditorView(api: api, phone: phone) } label: {
                        Label("Edit optional subjects", systemImage: "checklist")
                    }.disabled(store.mutationBusy || !api.accessAllowed)
                    Text("Review required and optional subjects. Changes are saved together and do not send a message.").font(.caption).foregroundStyle(.secondary)
                }.id("subjects")
                Section { NavigationLink("Calls") { ContactCallsView(api: api, phone: phone) }.disabled(!api.accessAllowed) }
                Section("Manual message") {
                    NavigationLink("Compose plain text to this student") {
                        StudentMessageComposer(api: api, students: store, phone: phone)
                    }.disabled(!MobileRules.canSend(student, snapshot: snapshot) || store.requiresVerification || store.mutationBusy)
                    Text("Requires active onboarding, Allowed activity and an open 24-hour window. Server support is checked before sending.").font(.caption).foregroundStyle(.secondary)
                }.id("messaging")
            } else {
                Text("Student details are unavailable. Return to Students and refresh.")
            }
            if store.actionError != nil || store.error != nil || store.actionNotice != nil || store.requiresVerification {
                Section("Management result") {
                    if let failure = store.actionError { Text(failure).foregroundStyle(.orange) }
                    if let failure = store.error { Text(failure).foregroundStyle(.orange) }
                    if let notice = store.actionNotice { Text(notice).foregroundStyle(.secondary) }
                    Button("Refresh Students") { Task { await store.refresh() } }
                        .disabled(store.mutationBusy || store.loading || !api.accessAllowed)
                }
            }
        }.scrollContentBackground(.hidden).modifier(StudentAppearance())
        .scrollPosition(id: scrollAnchor, anchor: .top)
        .onChange(of: api.accessAllowed) { _, allowed in if !allowed { pending = nil } }
        .navigationTitle("Student Details").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(store.mutationBusy)
        .onAppear { store.claimVisibility(refreshOwner); visible = true }
        .onDisappear { visible = false; store.suspend(owner: refreshOwner, preserveVerification: api.accessAllowed || api.retainsReadSnapshots) }
        .task(id: "\(refreshEnabled)|\(api.latestReportsContext)") {
            guard refreshEnabled else { store.suspend(owner: refreshOwner, clear: !api.accessAllowed && !api.retainsReadSnapshots, preserveVerification: api.accessAllowed || api.retainsReadSnapshots); return }
            await store.refreshIfNeeded()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard refreshEnabled && !Task.isCancelled else { return }
                await store.refresh()
            }
        }
        .refreshable { if refreshEnabled { await store.refresh() } }
        .confirmationDialog(pending.map { "\($0.title)?" } ?? "Confirm student action",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible, presenting: pending) { action in
                Button(action.title, role: action == .remove || action == .block ? .destructive : nil) {
                    Task {
                        let succeeded = await store.manage(phone: phone, action: action)
                        if succeeded && action == .remove { dismiss() }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { action in Text(action.explanation + " Authorize on your iPhone next.") }
    }

    private func timestamp(_ value: Date?) -> String {
        guard let value else { return "Unavailable" }
        return value.formatted(date: .abbreviated, time: .shortened)
    }
    private func actions(for status: StudentActivityStatus) -> [StudentManagementAction] {
        StudentManagementAction.available(for: status)
    }
}

private struct StudentActivityBadge: View {
    let status: StudentActivityStatus
    var body: some View { StudentStatusPill(status: status) }
}







