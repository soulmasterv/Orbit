import SwiftUI

struct ClasseraSubscriberWorkspace: View {
    @ObservedObject var api: ServerAPI
    var onSnapshotLoaded: (() -> Void)? = nil
    var initialChannel: ClasseraReportChannel = .whatsapp
    @Environment(\.scenePhase) private var phase
    @State private var selected = ClasseraReportChannel.whatsapp
    @State private var appeared = false
    @State private var value: ClasseraSMSDirectory?
    @State private var saved: [String: ClasseraSMSStudent] = [:]
    @State private var search = ""
    @State private var busy = false
    @State private var error: String?
    @State private var generation = UUID()
    @State private var loadedContext: UUID?
    @State private var loadedRevision = -1
    @State private var loadedAt: Date?
    @State private var add = false
    @State private var newPhone = ""
    @State private var newName = ""
    @State private var creating = false
    @State private var createdPhone: String?
    private var active: Bool { api.accessAllowed && phase != .background }
    private var identities: [ClasseraSMSStudent] { (value?.students ?? []).map { saved[$0.phone] ?? $0 } }
    private func subscriptions(_ student: ClasseraSMSStudent, channel: ClasseraReportChannel) -> [ClasseraSMSStudent.Subscription] {
        student.subscriptions.filter { ($0.channels?.selected == channel || ($0.channels == nil && channel == .whatsapp)) }
    }
    private func count(_ channel: ClasseraReportChannel) -> Int { identities.filter { !subscriptions($0, channel: channel).isEmpty }.count }
    private var students: [ClasseraSMSStudent] {
        let matching = identities.filter { student in
            (search.isEmpty || "\(student.name) \(student.phone)".localizedCaseInsensitiveContains(search)) &&
            (!subscriptions(student, channel: selected).isEmpty || (student.subscriptions.isEmpty && selected == .whatsapp))
        }
        return matching.filter { !$0.isSuspended } + matching.filter(\.isSuspended)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 26) {
                channelTab(.whatsapp); channelTab(.sms); Spacer(minLength: 0)
            }.padding(.horizontal, 20).overlay(alignment: .bottom) { Divider().padding(.horizontal, 20) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    VStack(spacing: 12) {
                        StudentSearchField(text: $search)
                        HStack {
                            Text("\(students.count) \(students.count == 1 ? "contact" : "contacts")").font(.caption).foregroundStyle(StudentPalette.secondary)
                            Spacer()
                        }
                        if selected == .sms, value?.production_approved == false { Text("SMS sending is off pending approval.").font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading) }
                        if busy && value == nil { ProgressView("Loading contacts…") }
                        if let error { Text(error + " Pull down to retry.").foregroundStyle(.orange) }
                    }.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 8)
                    ForEach(Array(students.enumerated()), id: \.element.id) { index, student in
                        NavigationLink { ClasseraStudentEditor(api: api, phone: student.phone, channel: selected) } label: {
                            StudentCompactRow(name: student.name.isEmpty ? student.phone : student.name,
                                phone: student.phone,
                                chips: subscriptions(student, channel: selected).map { selected == .sms ? $0.class_name + ($0.status == "active" ? "" : " · " + $0.statusLabel) : $0.directoryLabel },
                                status: StudentActivityStatus(rawValue: student.activity_status) ?? .unknown,
                                alternate: index % 2 == 1)
                        }.buttonStyle(.plain)
                        Divider().padding(.horizontal, 20)
                    }
                    if !busy && error == nil && students.isEmpty { ContentUnavailableView(selected == .sms ? "No SMS contacts" : "No matching contacts", systemImage: "person.2", description: Text(selected == .sms ? "Move a subscriber from WhatsApp. Their identity and classes stay the same." : "Try another name, phone or class.")) }
                }
            }.refreshable { await load() }
        }
        .modifier(StudentAppearance())
        .navigationTitle("Classera").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink { ClasseraMonitoringView(api: api, initialTab: 1) } label: {
                    Image(systemName: "chart.bar.doc.horizontal")
                }.accessibilityLabel("Delivery history and statistics")
            }
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink { ClasseraGeneralSettingsView(api: api, whatsappActions: selected == .whatsapp) } label: {
                    Image(systemName: "slider.horizontal.3")
                }.accessibilityLabel("Classera settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { newPhone = ""; newName = ""; error = nil; add = true } label: {
                    Image(systemName: "plus").font(.headline)
                }.accessibilityLabel("Add Classera subscriber").disabled(!api.accessAllowed || !api.canControl)
            }
        }
        .sheet(isPresented: $add) {
            NavigationStack {
                Form {
                    Section("Student") {
                        OrbitPhoneNumberField(prompt: "Phone — 01xxxxxxxxx", text: $newPhone, canPick: api.accessAllowed && !creating)
                        TextField("Name", text: $newName).textContentType(.name)
                    }
                    if creating { ProgressView("Adding profile…") }
                    if let error { Text(error).foregroundStyle(.orange) }
                }.modifier(StudentAppearance()).navigationTitle("Add subscriber")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { add = false }.disabled(creating) }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Add") { Task { await createProfile() } }
                                .disabled(creating || newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ClasseraPhone.normalized(newPhone) == nil)
                        }
                    }.interactiveDismissDisabled(creating)
            }
        }
        .navigationDestination(isPresented: Binding(get: { createdPhone != nil }, set: { if !$0 { createdPhone = nil } })) {
            if let createdPhone { ClasseraStudentEditor(api: api, phone: createdPhone) }
        }
        .onAppear { if !appeared { selected = initialChannel; appeared = true } }
        .task(id: "\(api.latestReportsContext)|\(active)|\(api.classeraDirectoryRevision)") {
            generation = UUID(); busy = false
            if loadedContext != api.latestReportsContext || (!api.accessAllowed && !api.retainsReadSnapshots) {
                value = nil; saved = [:]; error = nil; search = ""; loadedAt = nil; loadedContext = api.latestReportsContext
            }
            if active && (value == nil || loadedRevision != api.classeraDirectoryRevision || Date().timeIntervalSince(loadedAt ?? .distantPast) > 120) { await load(automatic: true) }
        }
    }
    private func channelTab(_ channel: ClasseraReportChannel) -> some View {
        Button { selected = channel } label: {
            HStack(spacing: 7) { Text(channel.title).font(.subheadline.weight(selected == channel ? .semibold : .regular)); Text("\(count(channel))").font(.caption).foregroundStyle(StudentPalette.secondary) }
                .foregroundStyle(selected == channel ? .white : StudentPalette.secondary).padding(.vertical, 13)
                .overlay(alignment: .bottom) { if selected == channel { Rectangle().fill(Color.blue).frame(height: 2) } }
        }.buttonStyle(.plain).accessibilityAddTraits(selected == channel ? .isSelected : [])
    }
    private func load(automatic: Bool = false) async {
        guard active, !busy else { return }
        // Navigation/task identity can be reevaluated several times while the
        // detail view settles. Do not turn that into a GET tight loop.
        if automatic, let loadedAt, Date().timeIntervalSince(loadedAt) < 2 { return }
        let epoch = generation; busy = true
        defer { if epoch == generation { busy = false } }
        do { let result = try await api.classeraChannelDirectory(); guard epoch == generation, active, !Task.isCancelled else { return }; value = result; saved = [:]; error = nil; loadedAt = Date(); loadedRevision = api.classeraDirectoryRevision; onSnapshotLoaded?() }
        catch {
            guard epoch == generation, active, !Task.isCancelled else { return }
            if let failure = error as? HTTPFailure {
                switch failure.status {
                case 401, 403: self.error = "Authentication failed. Check the Orbit connection in Settings."
                case 404, 501: self.error = "The subscriber service is not available on this server yet."
                case 503: self.error = "The subscriber service is temporarily unavailable."
                default: self.error = "Subscribers could not be loaded. Retry."
                }
            } else {
                self.error = "Subscribers could not be loaded. Check the Orbit connection and retry."
            }
        }
    }
    private func createProfile() async {
        guard !creating, let phone = ClasseraPhone.normalized(newPhone), api.accessAllowed, api.canControl else { return }
        creating = true; defer { creating = false }
        do {
            _ = try await api.createClasseraProfile(phone: phone, name: newName.trimmingCharacters(in: .whitespacesAndNewlines))
            add = false; createdPhone = phone
            await load()
        } catch { self.error = "The subscriber could not be added. Check the phone and try again." }
    }
}

struct ClasseraSubscriberProfile: View {
    @ObservedObject var api: ServerAPI
    let phone: String
    var onSave: (ClasseraSMSStudent) -> Void = { _ in }
    var body: some View { ClasseraChannelControls(api: api, phone: phone, onSave: onSave) }
}

struct ClasseraChannelControls: View {
    @ObservedObject var api: ServerAPI
    let phone: String
    var onSave: (ClasseraSMSStudent) -> Void = { _ in }
    @Environment(\.scenePhase) private var phase
    @State private var value: ClasseraSMSStudent?
    @State private var pending: ClasseraChannelChange?
    @State private var busy = false
    @State private var uncertain = false
    @State private var error: String?
    @State private var generation = UUID()
    @State private var loadedContext: UUID?
    @State private var loadedRevision = -1
    @State private var loadedAt: Date?
    @State private var writing = false
    private var active: Bool { api.accessAllowed && phase != .background }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 25) {
                if let value {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(value.name.isEmpty ? value.phone : value.name).font(.title2.weight(.semibold))
                        Text(value.phone).font(.subheadline).monospacedDigit().foregroundStyle(.secondary).textSelection(.enabled)
                        if value.activity_status != "allowed" { Text(value.activityLabel).font(.caption).foregroundStyle(.orange) }
                    }.padding(.top, 18)
                    ForEach(value.subscriptions) { sub in
                        VStack(alignment: .leading, spacing: 13) {
                            caption("Daily report")
                            HStack { Text(sub.class_name).font(.headline); Spacer(); Text(sub.channels?.selected.title ?? "Unavailable").font(.subheadline).foregroundStyle(.blue) }
                            VStack(spacing: 0) {
                                detailRow("Subscription", sub.statusLabel)
                                if sub.channels?.selected != .sms {
                                    Divider()
                                    detailRow("AI analysis", sub.aiStateLabel)
                                }
                            }.padding(.horizontal, 16).background(StudentPalette.surface, in: RoundedRectangle(cornerRadius: 16))
                            if let state = sub.channels, state.valid {
                                if state.selected == .sms && (!sub.sms.opted_in || sub.sms.verified_at == nil) {
                                    Button("Review SMS activation") { choose(.sms, value, sub) }
                                        .disabled(busy || uncertain || !api.canControl || phase != .active || !sub.can_opt_in)
                                }
                                let destination: ClasseraReportChannel = state.selected == .sms ? .whatsapp : .sms
                                Button { choose(destination, value, sub) } label: {
                                    HStack { Text("Move to \(destination.title)").fontWeight(.semibold); Spacer(); Image(systemName: "arrow.right") }
                                        .padding(16).frame(maxWidth: .infinity).background(Color.blue.opacity(0.16), in: RoundedRectangle(cornerRadius: 13))
                                }.buttonStyle(.plain).foregroundStyle(.blue).disabled(busy || uncertain || !api.canControl || phase != .active || (destination == .sms && !sub.can_opt_in))
                                if destination == .sms && !sub.can_opt_in { Text("SMS is unavailable for this subscription.").font(.caption).foregroundStyle(.secondary) }
                                if state.selected == .sms, let reason = state.smsStatus { Text(reason).font(.caption).foregroundStyle(.orange) }
                            } else { Text("Channel switching needs the server update.").font(.caption).foregroundStyle(.orange) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        caption("History")
                        NavigationLink { ClasseraChannelHistoryView(api: api, phone: phone) } label: { navigationRow("Delivery history") }.buttonStyle(.plain)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        caption("Controls")
                        NavigationLink { ClasseraStudentEditor(api: api, phone: phone) } label: { navigationRow("Manage subscriber") }.buttonStyle(.plain)
                    }
                }
                if busy { ProgressView(value == nil ? "Loading subscriber…" : "Moving subscriber…") }
                if let error {
                    Text(error).foregroundStyle(.orange)
                    if value == nil && error == "No Classera subscriptions yet." {
                        NavigationLink { ClasseraStudentEditor(api: api, phone: phone) } label: {
                            HStack { Text("Add a class subscription").foregroundStyle(.blue); Spacer(); Image(systemName: "chevron.right").font(.caption) }
                                .padding(18).background(StudentPalette.surface, in: RoundedRectangle(cornerRadius: 16))
                        }.buttonStyle(.plain)
                    }
                    Button("Refresh") { Task { await load() } }.disabled(busy)
                }
            }.padding(.horizontal, 22).padding(.bottom, 28)
        }
        .modifier(StudentAppearance())
        .navigationTitle("Subscriber").navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .confirmationDialog("Move report delivery?", isPresented: Binding(get: { pending != nil }, set: { if !$0 && !busy { pending = nil } }), titleVisibility: .visible) {
            if let pending {
                Button("Move to \(pending.channel.title)") {
                    // Capture the immutable change before SwiftUI dismisses the
                    // dialog; do not let the binding teardown erase the action.
                    let change = pending
                    self.pending = nil
                    Task { await save(change) }
                }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            if let pending { Text("\(pending.class_name) · \(phone)\nReports will use \(pending.channel.title) only. Class membership and AI preference stay unchanged.\(pending.channel == .sms ? "\nBy confirming, you confirm the recipient agreed to SMS and controls this number. This records a fresh consent review. Production SMS remains off until separately approved." : "")") }
        }
        .task(id: "\(api.latestReportsContext)|\(active)|\(api.classeraDirectoryRevision)") {
            // A lifecycle refresh must never reset an in-flight move.
            if !busy { generation = UUID(); pending = nil }
            if writing { writing = false; uncertain = true; error = "Refresh to verify the last move before trying again." }
            if loadedContext != api.latestReportsContext || (!api.accessAllowed && !api.retainsReadSnapshots) {
                value = nil; uncertain = false; error = nil; loadedAt = nil; loadedContext = api.latestReportsContext
            }
            if active && (value == nil || uncertain || loadedRevision != api.classeraDirectoryRevision || Date().timeIntervalSince(loadedAt ?? .distantPast) > 120) { await load() }
        }
    }
    private func caption(_ text: String) -> some View { Text(text).font(.caption).foregroundStyle(.secondary).textCase(.uppercase) }
    private func detailRow(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(title); Spacer(); Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }.font(.subheadline).padding(.vertical, 17)
    }
    private func navigationRow(_ text: String) -> some View {
        HStack { Text(text).foregroundStyle(.blue); Spacer(); Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
            .font(.subheadline).padding(18).background(StudentPalette.surface, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
    }
    private func choose(_ channel: ClasseraReportChannel, _ student: ClasseraSMSStudent, _ subscription: ClasseraSMSStudent.Subscription) {
        guard !busy, !uncertain else { return }; pending = .init(student: student, subscription: subscription, channel: channel)
    }
    private func load() async {
        guard active, !busy else { return }; let epoch = generation; busy = true
        defer { if epoch == generation { busy = false } }
        do { let result = try await api.classeraChannelStudent(phone); guard epoch == generation, active, !Task.isCancelled else { return }; value = result; uncertain = false; error = nil; loadedAt = Date(); loadedRevision = api.classeraDirectoryRevision }
        catch {
            guard epoch == generation, active, !Task.isCancelled else { return }
            if let http = error as? HTTPFailure, http.status == 404 {
                // A newly added contact has a directory profile but no class
                // subscription yet. Treat that as an empty state, not a failed
                // channel refresh.
                self.error = "No Classera subscriptions yet."
            } else {
                self.error = "Channels could not be refreshed. Try again."
            }
            loadedAt = Date()
        }
    }
    private func save(_ change: ClasseraChannelChange) async {
        guard active, phase == .active, !busy, !uncertain else { return }
        guard change.valid else { error = "The server did not return a valid channel revision. Refresh before moving this subscriber."; return }
        guard api.canControl else { error = "Orbit is not authorized for this action. Refresh the dashboard, then try again."; return }
        let epoch = generation; busy = true; writing = true
        defer { if epoch == generation { busy = false; pending = nil; writing = false } }
        do { let result = try await api.setClasseraChannel(phone, change: change); guard epoch == generation, active, !Task.isCancelled else { return }; value = result; onSave(result); error = nil; loadedAt = Date() }
        catch { guard epoch == generation, active, !Task.isCancelled else { return }; uncertain = true; self.error = "The switch was not confirmed. Refresh before trying again. No automatic retry will be made." }
    }
}

struct ClasseraChannelHistoryView: View {
    @ObservedObject var api: ServerAPI
    let phone: String
    var body: some View {
        List {
            NavigationLink("WhatsApp") { ClasseraMonitoringView(api: api, initialTab: 1, initialSearch: phone) }
            NavigationLink("SMS") { ClasseraSMSDetailView(api: api, phone: phone) }
        }.navigationTitle("Delivery history").navigationBarTitleDisplayMode(.inline)
    }
}
