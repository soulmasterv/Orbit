import SwiftUI

private struct ContactsDeliveryRow: Identifiable {
    let id: String
    let channel: String
    let phone: String
    let name: String
    let className: String
    let status: String
    let occurredAt: Double?
    let detail: String
}

struct ContactsDeliveryHistoryView: View {
    @ObservedObject var api: ServerAPI
    @Environment(\.scenePhase) private var phase
    @State private var directory: ClasseraSMSDirectory?
    @State private var whatsapp: ClasseraHistoryResponse?
    @State private var channel = "all"
    @State private var status = "all"
    @State private var search = ""
    @State private var busy = false
    @State private var error: String?

    private var rows: [ContactsDeliveryRow] {
        var result = (whatsapp?.records ?? []).map { record in
            ContactsDeliveryRow(id: "wa-\(record.id)", channel: "WhatsApp", phone: record.phone,
                name: record.student ?? record.phone, className: record.class_id,
                status: record.status, occurredAt: record.created_at.map(Double.init),
                detail: record.report)
        }
        for student in directory?.students ?? [] {
            for (index, item) in (student.delivery_history ?? []).enumerated() {
                let action = item["action"]?.text ?? item["status"]?.text ?? "Recorded"
                let className = item["class_id"]?.text ?? item["class_name"]?.text ?? "Class not recorded"
                let stamp = item["at"]?.timestamp ?? item["created_at"]?.timestamp
                let detail = item["report"]?.text ?? item["report_date"]?.text ?? item["evidence"]?.text ?? "SMS delivery activity"
                result.append(ContactsDeliveryRow(id: "sms-\(student.phone)-\(index)", channel: "SMS",
                    phone: student.phone, name: student.name.isEmpty ? student.phone : student.name,
                    className: className, status: action.replacingOccurrences(of: "_", with: " "),
                    occurredAt: stamp, detail: detail))
            }
        }
        return result.filter { row in
            (channel == "all" || row.channel.lowercased() == channel) &&
            (status == "all" || row.status.lowercased().contains(status)) &&
            (search.isEmpty || "\(row.name) \(row.phone) \(row.className) \(row.detail)".localizedCaseInsensitiveContains(search))
        }.sorted { ($0.occurredAt ?? 0) > ($1.occurredAt ?? 0) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Picker("Channel", selection: $channel) {
                    Text("All channels").tag("all")
                    Text("WhatsApp").tag("whatsapp")
                    Text("SMS").tag("sms")
                }.pickerStyle(.segmented)
                Picker("Status", selection: $status) {
                    Text("All statuses").tag("all")
                    Text("Delivered").tag("delivered")
                    Text("Read").tag("read")
                    Text("Failed").tag("failed")
                    Text("Queued").tag("queued")
                    Text("Accepted").tag("accepted")
                    Text("Unknown").tag("unknown")
                }
                TextField("Search name, phone, class or report", text: $search)
                    .textFieldStyle(.roundedBorder)
                if busy { ProgressView("Loading delivery history…") }
                if let error { Text(error + " Pull down to retry.").font(.caption).foregroundStyle(.orange) }
                Text("\(rows.count) records").font(.caption).foregroundStyle(.secondary)
                if rows.isEmpty && !busy {
                    ContentUnavailableView("No matching delivery records", systemImage: "tray",
                        description: Text("Change the filters or pull down to refresh."))
                }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(row.name).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(row.status.capitalized).font(.caption.weight(.medium))
                                .foregroundStyle(row.status.lowercased().contains("fail") ? .orange : StudentPalette.accent)
                        }
                        HStack {
                            Text(row.channel).font(.caption.weight(.semibold)).foregroundStyle(StudentPalette.accent)
                            Text(row.phone).font(.caption).monospacedDigit()
                        }
                        Text("\(row.className) · \(row.detail)").font(.caption).foregroundStyle(.secondary)
                        Text(ClasseraDeliveryClock.label(row.occurredAt.map { Int($0) }))
                            .font(.caption2).foregroundStyle(.secondary)
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudentPalette.surface, in: RoundedRectangle(cornerRadius: 10))
                }
            }.padding(16)
        }
        .modifier(StudentAppearance())
        .navigationTitle("Delivery history")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(api.latestReportsContext)|\(phase == .active)|\(api.accessAllowed)") {
            guard phase == .active && api.accessAllowed else { return }
            await load()
        }
        .refreshable { await load() }
    }

    private func load() async {
        guard api.accessAllowed && phase == .active && !busy else { return }
        busy = true
        defer { busy = false }
        do {
            async let contacts = api.classeraChannelDirectory()
            async let reports = api.classeraDeliveryHistory(["limit": "100", "sort": "updated", "direction": "desc"])
            let (contactValue, reportValue) = try await (contacts, reports)
            guard api.accessAllowed && phase == .active && !Task.isCancelled else { return }
            directory = contactValue
            whatsapp = reportValue
            error = nil
        } catch {
            guard api.accessAllowed && phase == .active && !Task.isCancelled else { return }
            self.error = "Delivery history could not be loaded."
        }
    }
}
