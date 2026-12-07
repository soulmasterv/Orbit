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
            if let error { Text(error + " Pull down to retry.").foregroundStyle(.orange) }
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

struct ManualSMSOptions: Decodable {
    struct ClassOption: Decodable, Identifiable {
        let class_name: String; let revision: String; let can_send: Bool
        var id: String { class_name }
    }
    struct History: Decodable, Identifiable {
        let request_id: String; let class_name: String; let kind: String; let status: String; let created_at: Double
        var id: String { request_id }
    }
    let version: Int; let phone: String; let production_approved: Bool
    let classes: [ClassOption]; let history: [History]
}
struct ManualSMSPayload: Encodable {
    let request_id: String; let class_name: String; let kind: String
    let text: String; let expected_revision: String; let confirmed: Bool
}
struct ManualSMSReceipt: Decodable { let request_id: String; let status: String }

struct ClasseraManualSMSView: View {
    init(api: ServerAPI, phone: String, initialKind: String = "text") {
        self.api = api; self.phone = phone
        _kind = State(initialValue: initialKind)
    }
    @ObservedObject var api: ServerAPI
    let phone: String
    @State private var options: ManualSMSOptions?
    @State private var klass = "12F"
    @State private var kind = "text"
    @State private var text = ""
    @State private var busy = false
    @State private var error: String?
    @State private var status: String?
    @State private var locked = false
    @State private var pending: ManualSMSPayload?
    @State private var loadedContext: UUID?
    @State private var activeRequestID: String?
    @Environment(\.scenePhase) private var phase
    private var active: Bool { api.accessAllowed && phase == .active }
    private var selected: ManualSMSOptions.ClassOption? {
        if kind == "text" { return options?.classes.first(where: \.can_send) ?? options?.classes.first }
        return options?.classes.first { $0.class_name == klass }
    }
    var body: some View {
        Form {
            Section {
                Text(phone).textSelection(.enabled)
                if kind == "report" {
                    Picker("Class", selection: $klass) { ForEach(options?.classes ?? []) { Text($0.class_name).tag($0.class_name) } }
                }
                Picker("Send", selection: $kind) { Text("Text message").tag("text"); Text("Daily report").tag("report") }
                if kind == "text" { TextField("Message", text: $text, axis: .vertical).lineLimit(4...10) }
                Button("Review SMS") {
                    guard let selected else { return }
                    pending = ManualSMSPayload(request_id: UUID().uuidString.lowercased(), class_name: selected.class_name, kind: kind,
                        text: kind == "text" ? text.trimmingCharacters(in: .whitespacesAndNewlines) : "", expected_revision: selected.revision, confirmed: true)
                }.disabled(!active || !api.canControl || busy || locked || selected?.can_send != true || (kind == "text" && (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 1000)))
            }
            if options?.production_approved == false { Text("SMS sending is off").foregroundStyle(.orange) }
            if busy { ProgressView() }
            if let status { Text(status) }
            if let error { Text(error).foregroundStyle(.orange) }
            if let options {
                Section("Manual SMS history") {
                    ForEach(options.history) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(row.class_name) · \(row.kind == "report" ? "Daily report" : "Text")")
                            HStack { Text(row.status.capitalized); Spacer(); Text(Date(timeIntervalSince1970: row.created_at), format: .dateTime.month().day().hour(.defaultDigits(amPM: .abbreviated)).minute()) }
                        }
                    }
                }
            }
        }.navigationTitle("Send SMS").navigationBarTitleDisplayMode(.inline)
            .task(id: "\(api.latestReportsContext)|\(active)") {
                if loadedContext != api.latestReportsContext || (!api.accessAllowed && !api.retainsReadSnapshots) {
                    options = nil; pending = nil; text = ""; status = nil; error = nil; locked = false
                    loadedContext = api.latestReportsContext
                }
                if active { await load() } else { pending = nil }
            }
            .task(id: "sms-status-\(locked)-\(active)") {
                guard active, locked else { return }
                while !Task.isCancelled && active && locked {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    await load()
                }
            }
            .refreshable { await load() }
            .confirmationDialog("Send SMS to \(phone)?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { payload in
                Button("Send SMS") { Task { await send(payload) } }
                Button("Cancel", role: .cancel) { pending = nil }
            } message: { payload in Text(payload.kind == "text" ? payload.text : "Send the latest \(payload.class_name) daily report.") }
    }
    private func load() async {
        guard active, !busy else { return }; busy = true; defer { busy = false }
        let context = api.latestReportsContext
        do {
            let result = try await api.manualSMSOptions(phone)
            guard active, context == api.latestReportsContext, !Task.isCancelled else { return }
            options = result
            if !result.classes.contains(where: { $0.class_name == klass }), let first = result.classes.first { klass = first.class_name }
            if let requestID = activeRequestID, let latest = result.history.first(where: { $0.request_id == requestID }) {
                let state = latest.status.lowercased()
                locked = ["queued", "unknown", "accepted", "reserved", "sending"].contains(state)
                status = state.capitalized
                if !locked { activeRequestID = nil }
            }
            error = nil
        }
        catch { guard active, !ServerAPI.isRefreshCancellation(error) else { return }; self.error = "SMS controls could not load." }
    }
    private func send(_ payload: ManualSMSPayload) async {
        guard active, !busy, !locked else { return }; busy = true; pending = nil; defer { busy = false }
        do {
            let result = try await api.sendManualSMS(phone, payload: payload)
            guard active else { return }
            let normalized = result.status.lowercased()
            activeRequestID = result.request_id
            locked = !["failed", "rejected", "sent", "delivered"].contains(normalized)
            status = normalized == "queued" ? "Queued" : normalized.capitalized; error = nil
            await load()
        } catch {
            guard active else { return }
            if error is CancellationError { return }
            if let failure = error as? HTTPFailure, failure.status == 409 {
                // A manual-SMS 409 is a confirmed rejection. Show the API's
                // machine-readable reason instead of collapsing every case
                // into a generic stale-recipient message.
                locked = false; activeRequestID = nil
                let reason = failure.detail ?? "conflict"
                self.error = "SMS was rejected by the server (\(reason)). Pull down to refresh before trying again."
                return
            }
            if let failure = error as? ClasseraDirectoryFailure, failure == .conflict {
                locked = false; activeRequestID = nil
                self.error = "SMS was rejected because the recipient status changed or is no longer eligible. Refresh status before trying again."
                return
            }
            if let failure = error as? HTTPFailure, [400,401,403,404,422,503].contains(failure.status) {
                self.error = failure.status == 503 ? "SMS sending is unavailable." : "SMS was rejected. Refresh before trying again."
                return
            }
            // An uncertain result is deliberately locked to prevent a duplicate.
            locked = true; self.error = "Sending could not be confirmed. Check history before starting another message."
        }
    }
}
