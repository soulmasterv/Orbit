import SwiftUI

struct ClasseraSMSView: View {
    @ObservedObject var api: ServerAPI
    @Environment(\.scenePhase) private var phase
    @State private var value: ClasseraSMSDirectory?
    @State private var busy = false
    @State private var error: String?
    @State private var search = ""
    @State private var classChoice = ""
    @State private var smsChoice = "all"
    @State private var generation = UUID()
    private var active: Bool { api.accessAllowed && phase != .background }
    var body: some View {
        List {
            if let value {
                Section { Text(value.production_approved ? "Production fallback is enabled." : "Production fallback is off. Saving preferences sends no SMS.").font(.subheadline).foregroundStyle(.secondary) }
                Section {
                    Picker("Class", selection: $classChoice) { Text("All classes").tag(""); ForEach(value.classes) { Text($0.class_name).tag($0.class_name) } }
                    Picker("SMS preference", selection: $smsChoice) { Text("All").tag("all"); Text("SMS on").tag("on"); Text("SMS off").tag("off"); Text("Unverified").tag("unverified") }
                }
                ForEach(value.students.filter { student in
                    (search.isEmpty || "\(student.name) \(student.phone)".localizedCaseInsensitiveContains(search)) &&
                    student.subscriptions.contains { sub in
                        (classChoice.isEmpty || sub.class_name == classChoice) &&
                        (smsChoice == "all" || (smsChoice == "on" && sub.sms.opted_in) || (smsChoice == "off" && !sub.sms.opted_in) || (smsChoice == "unverified" && sub.sms.verified_at == nil))
                    }
                }) { student in
                    NavigationLink { ClasseraSMSDetailView(api: api, phone: student.phone) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(student.name.isEmpty ? student.phone : student.name).font(.headline)
                            Text(student.phone).font(.subheadline).foregroundStyle(.secondary)
                            ForEach(student.subscriptions) { sub in
                                Text("\(sub.class_name) · \(sub.sms.opted_in ? "SMS on" : "SMS off") · \(sub.sms.verified_at == nil ? "Unverified" : "Verified")").font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 4)
                    }
                }
                if value.students.isEmpty { Text("No Classera subscribers.").foregroundStyle(.secondary) }
            }
            if busy && value == nil { ProgressView("Loading SMS subscribers…") }
            if let error { Text(error).foregroundStyle(.orange); Button("Retry") { Task { await load() } }.disabled(busy) }
        }
        .navigationTitle("SMS subscribers").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Name or phone")
        .disabled(!api.accessAllowed)
        .task(id: "\(api.latestReportsContext)|\(active)") { generation = UUID(); value = nil; busy = false; error = nil; if active { await load() } }
        .refreshable { await load() }
    }
    private func load() async {
        guard active, !busy else { return }; let epoch = generation; busy = true
        defer { if epoch == generation { busy = false } }
        do { let result = try await api.classeraSMSDirectory(); guard epoch == generation, active, !Task.isCancelled else { return }; value = result; error = nil }
        catch { guard epoch == generation, active, !Task.isCancelled else { return }; self.error = "SMS subscribers could not be loaded. Try again." }
    }
}

struct ClasseraSMSDetailView: View {
    @ObservedObject var api: ServerAPI
    let phone: String
    @Environment(\.scenePhase) private var phase
    @State private var value: ClasseraSMSStudent?
    @State private var busy = false
    @State private var error: String?
    @State private var editing: String?
    @State private var generation = UUID()
    private var active: Bool { api.accessAllowed && phase != .background }
    var body: some View {
        Form {
            if let value {
                Section { Text(value.name).font(.headline); Text(value.phone).textSelection(.enabled); LabeledContent("Activity", value: value.activity_status.replacingOccurrences(of: "_", with: " ").capitalized) }
                ForEach(value.subscriptions) { sub in
                    Section(sub.class_name) {
                        LabeledContent("Subscription", value: sub.status.replacingOccurrences(of: "_", with: " ").capitalized)
                        LabeledContent("SMS", value: sub.sms.opted_in ? "Opted in" : "Off")
                        LabeledContent("Number verified", value: ClasseraSMSFormat.time(sub.sms.verified_at))
                        Button("Edit SMS preference") { editing = sub.class_name }.disabled(!api.canControl || busy)
                    }
                }
                history("Consent history", rows: value.consent_history ?? [])
                history("Delivery history", rows: value.delivery_history ?? [])
                history("Delivery events", rows: value.events ?? [])
            }
            if busy && value == nil { ProgressView("Loading subscriber…") }
            if let error { Text(error).foregroundStyle(.orange); Button("Refresh") { Task { await load() } }.disabled(busy) }
        }
        .navigationTitle("SMS preference").navigationBarTitleDisplayMode(.inline)
        .disabled(!api.accessAllowed)
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            if let value, let sub = value.subscriptions.first(where: { $0.class_name == editing }) {
                ClasseraSMSEditView(api: api, student: value, subscription: sub) { editing = nil; Task { await load() } }
            }
        }
        .task(id: "\(api.latestReportsContext)|\(active)") { generation = UUID(); value = nil; busy = false; editing = nil; error = nil; if active { await load() } }
        .refreshable { await load() }
    }
    @ViewBuilder private func history(_ title: String, rows: [[String: ClasseraSMSField]]) -> some View {
        Section(title) {
            if rows.isEmpty { Text("No records.").foregroundStyle(.secondary) }
            ForEach(Array(rows.prefix(100).enumerated()), id: \.offset) { _, row in
                VStack(alignment: .leading, spacing: 5) {
                    Text((row["action"]?.text ?? row["status"]?.text ?? "Recorded").replacingOccurrences(of: "_", with: " ").capitalized).font(.headline)
                    Text(ClasseraSMSFormat.time(row["at"]?.timestamp ?? row["created_at"]?.timestamp)).font(.caption).foregroundStyle(.secondary)
                    if let klass = row["class_id"]?.text ?? row["class_name"]?.text { Text(klass).font(.subheadline) }
                    if let date = row["report_date"]?.text { Text(date).font(.subheadline) }
                    if let evidence = row["evidence"]?.text { Text(evidence).font(.subheadline) }
                    if let test = row["test"]?.text, test != "0" && test != "No" { Text("Historical owner test").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
    private func load() async {
        guard active, !busy else { return }; let epoch = generation; busy = true
        defer { if epoch == generation { busy = false } }
        do { let result = try await api.classeraSMSStudent(phone); guard epoch == generation, active, !Task.isCancelled else { return }; value = result; error = nil }
        catch { guard epoch == generation, active, !Task.isCancelled else { return }; self.error = "SMS preference could not be refreshed. Try again." }
    }
}

struct ClasseraSMSEditView: View {
    @ObservedObject var api: ServerAPI
    let student: ClasseraSMSStudent
    let subscription: ClasseraSMSStudent.Subscription
    let finished: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var confirmed = false
    @State private var evidence = ""
    @State private var review = false
    @State private var busy = false
    @State private var error: String?
    @State private var uncertain = false
    private var change: ClasseraSMSChange { .init(student: student, subscription: subscription, confirmed: confirmed, evidence: evidence) }
    var body: some View {
        NavigationStack {
            Form {
                Section { Text(student.name).font(.headline); Text(student.phone); Text(subscription.class_name) }
                Section {
                    Toggle("Recipient consents to SMS and owns this number", isOn: $confirmed)
                        .disabled(!subscription.can_opt_in && !subscription.sms.opted_in)
                    Text("Checking confirms SMS consent and records number verification when needed. Unchecking opts out. Existing verification is retained.").font(.caption).foregroundStyle(.secondary)
                    if !subscription.can_opt_in { Text("This WhatsApp subscription is not currently eligible for SMS opt-in.").foregroundStyle(.orange) }
                }
                Section("Fresh consent record") {
                    TextField("How was consent confirmed?", text: $evidence, axis: .vertical).lineLimit(3...6)
                    Text("8–500 characters. Record the recipient’s explicit decision; WhatsApp membership is not SMS consent.").font(.caption).foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.orange) }
                Button("Review changes") { review = true }.disabled(busy || uncertain || !change.valid || (confirmed && !subscription.can_opt_in) || !api.canControl || phase != .active)
                if busy { ProgressView("Saving preference…") }
            }
            .disabled(busy)
            .navigationTitle("SMS consent").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(uncertain ? "Refresh and close" : "Cancel") { if uncertain { finished() }; dismiss() }.disabled(busy) } }
            .confirmationDialog("Save SMS preference?", isPresented: $review, titleVisibility: .visible) {
                Button("Save \(confirmed ? "opt-in" : "opt-out")") { Task { await save() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("\(student.phone) · \(subscription.class_name)\n\(confirmed ? "SMS consent confirmed" : "SMS opted out")\nNo SMS will be sent by saving this preference.") }
            .onAppear { confirmed = subscription.sms.opted_in }
            .onChange(of: api.latestReportsContext) { _, _ in dismiss() }
            .onChange(of: api.accessAllowed) { _, allowed in if !allowed { dismiss() } }
            .onChange(of: phase) { _, phase in if phase == .background { dismiss() } }
        }.interactiveDismissDisabled(busy)
    }
    private func save() async {
        guard !busy, !uncertain, change.valid, api.canControl, phase == .active else { return }; busy = true; defer { busy = false }
        do { _ = try await api.saveClasseraSMSPreference(student.phone, change: change); finished(); dismiss() }
        catch ClasseraDirectoryFailure.conflict { uncertain = true; self.error = "The subscriber or preference changed. Close, refresh, and record a new consent review." }
        catch { uncertain = true; self.error = "Saving was not confirmed. Close and refresh before trying again; this request will not be retried." }
    }
}
