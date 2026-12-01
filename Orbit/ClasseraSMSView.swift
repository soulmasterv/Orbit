import SwiftUI

struct ClasseraSMSView: View {
    @ObservedObject var api: ServerAPI
    var body: some View { ClasseraSubscriberWorkspace(api: api, initialChannel: .sms) }
}

struct ClasseraSMSDetailView: View {
    @ObservedObject var api: ServerAPI
    let phone: String
    @Environment(\.scenePhase) private var phase
    @State private var value: ClasseraSMSStudent?
    @State private var busy = false
    @State private var error: String?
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
                    }
                }
                history("Consent history", rows: value.consent_history ?? [])
                history("Delivery history", rows: value.delivery_history ?? [])
                history("Delivery events", rows: value.events ?? [])
            }
            if busy && value == nil { ProgressView("Loading subscriber…") }
            if let error { Text(error).foregroundStyle(.orange); Button("Refresh") { Task { await load() } }.disabled(busy) }
        }
        .navigationTitle("SMS history").navigationBarTitleDisplayMode(.inline)
        .disabled(!api.accessAllowed)
        .task(id: "\(api.latestReportsContext)|\(active)") { generation = UUID(); value = nil; busy = false; error = nil; if active { await load() } }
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
