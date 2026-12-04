import SwiftUI

struct PersonalSMSReceipt: Decodable, Identifiable {
    let id: String; let phone: String; let status: String; let created_at: Double; let text: String?
}
struct PersonalSMSOutbox: Decodable {
    let version: Int; let production_enabled: Bool; let max_segments: Int
    let messages: [PersonalSMSReceipt]
}
struct PersonalSMSPayload: Encodable {
    let request_id: String; let phone: String; let text: String; let confirmed: Bool
}

struct PersonalSMSView: View {
    @ObservedObject var api: ServerAPI
    @Environment(\.scenePhase) private var phase
    @State private var outbox: PersonalSMSOutbox?
    @State private var phone = ""
    @State private var text = ""
    @State private var pending: PersonalSMSPayload?
    @State private var submitting = false
    @State private var loading = false
    @State private var locked = false
    @State private var error: String?
    @State private var receipt: PersonalSMSReceipt?
    @State private var context: UUID?
    private var active: Bool { api.accessAllowed && phase == .active }
    private var canSend: Bool {
        active && api.canControl && !submitting && !locked && outbox?.production_enabled == true &&
        OrbitCallerNumber.normalized(phone) != nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= 1000
    }
    var body: some View {
        List {
            Section {
                NavigationLink {
                    PersonalSMSConversationView(api: api, phone: phone, messages: outbox?.messages.filter { $0.phone == phone } ?? [])
                } label: {
                    Label("Open conversation", systemImage: "message.fill")
                }.disabled(OrbitCallerNumber.normalized(phone) == nil)
                OrbitPhoneNumberField(prompt: "Phone number", text: $phone, canPick: active && !submitting && !locked)
                TextField("Message", text: $text, axis: .vertical).lineLimit(4...12)
                Button("Send SMS") {
                    guard let normalized = OrbitCallerNumber.normalized(phone) else { return }
                    pending = PersonalSMSPayload(request_id: UUID().uuidString.lowercased(), phone: normalized,
                        text: text.trimmingCharacters(in: .whitespacesAndNewlines), confirmed: true)
                }.disabled(!canSend)
            }.disabled(submitting || locked)
            if let receipt { LabeledContent(receipt.phone, value: receipt.status.capitalized) }
            if locked {
                Button("New message") { phone = ""; text = ""; receipt = nil; error = nil; locked = false }
            }
            if outbox?.production_enabled == false { Text("SMS sending is off").foregroundStyle(.orange) }
            if let error { Text(error).foregroundStyle(.orange) }
            if loading || submitting { ProgressView() }
            Section("Conversations") {
                ForEach(Array(conversations.enumerated()), id: \.element.phone) { _, conversation in
                    NavigationLink {
                        PersonalSMSConversationView(api: api, phone: conversation.phone, messages: conversation.messages)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack { Text(conversation.phone).font(.headline); Spacer(); Text(conversation.messages.last?.status.capitalized ?? "") }
                            Text(conversation.messages.last?.text ?? "Message").lineLimit(1).foregroundStyle(.secondary)
                            if let latest = conversation.messages.last { Text(Self.time(latest.created_at)).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
                if conversations.isEmpty { Text("No conversations yet.").foregroundStyle(.secondary) }
                Button("Refresh") { Task { await load() } }.disabled(loading || !active)
            }
            Section("Recent messages") {
                ForEach(outbox?.messages ?? []) { message in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack { Text(message.phone); Spacer(); Text(message.status.capitalized) }
                        Text(message.text ?? "Message")
                        Text(Self.time(message.created_at)).foregroundStyle(.secondary)
                    }
                }
            }
        }.navigationTitle("SMS").navigationBarTitleDisplayMode(.inline)
            .task(id: "\(api.latestReportsContext)|\(active)") {
                if context != api.latestReportsContext || (!api.accessAllowed && !api.retainsReadSnapshots) {
                    outbox = nil; phone = ""; text = ""; pending = nil; receipt = nil; error = nil; locked = false
                    context = api.latestReportsContext
                }
                if active && !submitting { await load() }
            }
            .confirmationDialog("Send SMS to \(pending?.phone ?? "")?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { value in
                Button("Send SMS") { Task { await send(value) } }
                Button("Cancel", role: .cancel) {}
            } message: { value in Text(value.text) }
    }
    private struct Conversation { let phone: String; let messages: [PersonalSMSReceipt] }
    private var conversations: [Conversation] {
        Dictionary(grouping: outbox?.messages ?? [], by: \.phone).map { Conversation(phone: $0.key, messages: $0.value.sorted { $0.created_at < $1.created_at }) }.sorted { ($0.messages.last?.created_at ?? 0) > ($1.messages.last?.created_at ?? 0) }
    }
    private func load() async {
        guard active, !loading else { return }; loading = true; defer { loading = false }
        let original = api.latestReportsContext
        do { let value = try await api.personalSMSOutbox(); guard active, original == api.latestReportsContext, !Task.isCancelled else { return }; outbox = value; error = nil }
        catch {
            guard active else { return }
            if let failure = error as? HTTPFailure {
                switch failure.status {
                case 401, 403: self.error = "SMS authentication failed. Check the Orbit connection in Settings."
                case 404, 501: self.error = "Personal SMS is not available on this server yet."
                case 503: self.error = "Personal SMS is temporarily unavailable."
                default: self.error = "SMS could not be refreshed. Retry."
                }
            } else {
                self.error = "SMS could not be refreshed. Check the Orbit connection and retry."
            }
        }
    }
    private func send(_ value: PersonalSMSPayload) async {
        guard canSend else { return }; submitting = true; pending = nil; defer { submitting = false }
        let original = api.latestReportsContext
        do {
            let result = try await api.sendPersonalSMS(value)
            guard active, original == api.latestReportsContext else { return }; receipt = result; locked = true; error = nil
            await load()
        } catch {
            guard active, original == api.latestReportsContext, !(error is CancellationError) else { return }
            if let response = error as? HTTPFailure, [400,401,403,404,409,422,503].contains(response.status) {
                self.error = response.status == 422 ? "Check the number and message length." : "SMS was rejected. Refresh before trying again."
            } else { locked = true; self.error = "Sending was not confirmed. Check the phone before sending again." }
        }
    }
    fileprivate static func time(_ value: Double) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Africa/Cairo"); formatter.dateFormat = "d MMM h:mm a"
        return formatter.string(from: Date(timeIntervalSince1970: value))
    }
}

struct PersonalSMSConversationView: View {
    @ObservedObject var api: ServerAPI
    let phone: String
    let messages: [PersonalSMSReceipt]
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .trailing, spacing: 10) {
                ForEach(messages) { message in
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(message.text ?? "Message")
                            .padding(.horizontal, 13).padding(.vertical, 9)
                            .background(Brand.accent.opacity(0.85), in: RoundedRectangle(cornerRadius: 17))
                            .foregroundStyle(.white)
                        Text("\(message.status.capitalized) · \(PersonalSMSView.time(message.created_at))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .trailing)
                }
                if messages.isEmpty { ContentUnavailableView("No messages", systemImage: "message") }
            }.padding()
        }.background(Brand.background).navigationTitle(phone).navigationBarTitleDisplayMode(.inline)
    }
}
