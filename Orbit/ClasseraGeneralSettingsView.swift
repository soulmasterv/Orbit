import SwiftUI

struct ClasseraChannelPolicySettings: Decodable {
    let version: Int; let default_channel: String; let revision: String
}
struct ClasseraChannelBulkOperation: Decodable, Identifiable {
    struct Recipient: Decodable, Identifiable {
        let phone: String; let name: String; let class_name: String
        var id: String { phone + ":" + class_name }
    }
    let id: String; let channel: String; let state: String
    let eligible: Int; let changed: Int; let skipped: Int; let unchanged: Int; let failed: Int
    let recipients: [Recipient]?
}
struct ClasseraChannelPolicyCommand: Encodable {
    let action: String
    var channel: String? = nil
    var request_id: String? = nil
    var expected_revision: String? = nil
    var operation_id: String? = nil
    var consent_reviewed: Bool? = nil
}

struct ClasseraGeneralSettingsView: View {
    @ObservedObject var api: ServerAPI
    var whatsappActions = true
    @Environment(\.scenePhase) private var phase
    @State private var settings: ClasseraChannelPolicySettings?
    @State private var draft = "whatsapp"
    @State private var busy = false
    @State private var error: String?
    @State private var uncertain = false
    @State private var operation: ClasseraChannelBulkOperation?
    @State private var operationID: String?
    @State private var confirmDefault = false
    @State private var confirmBulk = false
    @State private var forceClass = "12F"
    @State private var confirmForce = false
    @State private var forceResult: ClasseraSMSForceReceipt?
    @State private var loadedContext: UUID?
    private var active: Bool { api.accessAllowed && phase == .active }
    private var editable: Bool { active && api.canControl && !busy && !uncertain && settings != nil }
    var body: some View {
        Form {
            Section("Future subscriptions") {
                Picker("Default channel", selection: $draft) {
                    Text("WhatsApp").tag("whatsapp"); Text("SMS").tag("sms")
                }.disabled(!editable)
                Button("Save default") { confirmDefault = true }
                    .disabled(!editable || draft == settings?.default_channel)
            }
            Section("Existing subscriptions") {
                Button("Force all WhatsApp") { Task { await preview("whatsapp") } }.disabled(!editable)
                Button("Force all SMS") { Task { await preview("sms") } }.disabled(!editable)
                if let operation {
                    LabeledContent("Status", value: operation.state.capitalized)
                    LabeledContent("Eligible", value: String(operation.eligible))
                    LabeledContent("Changed", value: String(operation.changed))
                    LabeledContent("Skipped", value: String(operation.skipped))
                    LabeledContent("Unchanged", value: String(operation.unchanged))
                    if operation.failed > 0 { LabeledContent("Needs review", value: String(operation.failed)) }
                    if operation.state == "preview" {
                        Button("Review bulk move") { confirmBulk = true }.disabled(!editable)
                    }
                }
            }
            Section("Force SMS report") {
                Picker("Class", selection: $forceClass) {
                    Text("12F").tag("12F")
                    Text("12E").tag("12E")
                }.disabled(!editable)
                Button("Force-send today's report") { confirmForce = true }
                    .disabled(!editable)
                if let forceResult {
                    Text("Queued (forceResult.recipient_count) verified SMS subscribers for (forceResult.class_name).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let operation, operation.state == "preview", let recipients = operation.recipients {
                Section("Recipients") {
                    ForEach(recipients) { person in
                        VStack(alignment: .leading) {
                            Text(person.name.isEmpty ? person.phone : person.name)
                            Text(person.phone + " · " + person.class_name).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if whatsappActions {
                Section { NavigationLink("WhatsApp actions") { ClasseraActionsView(api: api) } }
            }
            if busy { ProgressView() }
            if let error { Text(error).foregroundStyle(.orange) }
            Button("Refresh") { Task { await load(force: true) } }.disabled(busy || !active)
        }.navigationTitle("Classera settings").navigationBarTitleDisplayMode(.inline)
            .task(id: "\(api.latestReportsContext)|\(active)") {
                if loadedContext != api.latestReportsContext {
                    settings = nil; operation = nil; operationID = nil; uncertain = false; error = nil
                    loadedContext = api.latestReportsContext
                }
                if active { await load(force: false) }
                else if !api.accessAllowed { settings = nil; operation = nil; operationID = nil; uncertain = false }
            }
            .confirmationDialog("Change future default?", isPresented: $confirmDefault) {
                Button("Save default") { Task { await saveDefault() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Existing channel choices stay saved. An SMS default never creates recipient consent or verification.") }
            .confirmationDialog("Move eligible subscriptions?", isPresented: $confirmBulk) {
                Button("Confirm bulk move") { Task { await apply() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text(operation?.channel == "sms" ? "By confirming, you verify that every listed recipient agreed to SMS and controls this number. Suspended and opted-out subscriptions are skipped. No message is sent now." : "Move the listed delivery channels to WhatsApp. Suspended and opted-out subscriptions are skipped. No message is sent now.") }
            .confirmationDialog("Force-send today's SMS report?", isPresented: $confirmForce) {
                Button("Force-send (forceClass)") { Task { await forceSend() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This queues the current (forceClass) report for verified SMS subscribers only. It does not change subscriptions.") }
    }
    private func load(force: Bool = false) async {
        guard active, !busy else { return }; busy = true; defer { busy = false }
        let context = api.latestReportsContext
        do {
            let result = try await api.classeraChannelPolicy(force: force)
            guard active, context == api.latestReportsContext, !Task.isCancelled else { return }
            settings = result; draft = result.default_channel
            if let operationID {
                do { operation = try await api.classeraBulkOperation(operationID) }
                catch let failure as HTTPFailure where failure.status == 404 {
                    self.operationID = nil; operation = nil
                }
            }
            uncertain = false; error = nil
        } catch { guard active else { return }; self.error = "Classera settings could not load." }
    }
    private func preview(_ channel: String) async {
        guard editable else { return }; busy = true; defer { busy = false }
        let id = UUID().uuidString.lowercased(); operationID = id
        do { operation = try await api.previewClasseraBulkChannel(ClasseraChannelPolicyCommand(action: "preview", channel: channel, request_id: id)); error = nil }
        catch { uncertain = true; self.error = "Preview was not confirmed. Refresh its status before trying again." }
    }
    private func apply() async {
        guard editable, let operation, operation.state == "preview" else { return }
        busy = true; defer { busy = false }
        do { self.operation = try await api.applyClasseraBulkChannel(ClasseraChannelPolicyCommand(action: "apply", operation_id: operation.id, consent_reviewed: operation.channel == "sms")); api.invalidateClasseraDirectorySnapshot(); error = nil }
        catch { uncertain = true; self.error = "Bulk move was not confirmed. Refresh its status; do not repeat it." }
    }
    private func saveDefault() async {
        guard editable, let settings else { return }; busy = true; defer { busy = false }
        do { self.settings = try await api.saveClasseraChannelPolicy(ClasseraChannelPolicyCommand(action: "default", channel: draft, expected_revision: settings.revision)); error = nil }
        catch { uncertain = true; self.error = "Default was not confirmed. Refresh to verify it." }
    }
    private func forceSend() async {
        guard editable else { return }; busy = true; defer { busy = false }
        do { forceResult = try await api.forceClasseraSMS(className: forceClass); error = nil }
        catch let failure as HTTPFailure where failure.status == 409 { error = "Today's report is not available yet." }
        catch { self.error = "Force-send could not be confirmed. Check delivery history before trying again." }
    }
}
