import SwiftUI

struct StudentCallsView: View {
    @ObservedObject var api: ServerAPI

    var body: some View {
        List {
            Section {
            NavigationLink {
                OrbitWhatsAppInboxView(api: api)
            } label: {
                Label("WhatsApp", systemImage: "message.fill")
            }
            .disabled(!api.accessAllowed)
            NavigationLink { PersonalSMSView(api: api) } label: {
                Label("SMS", systemImage: "bubble.left.fill")
            }.disabled(!api.accessAllowed)
            }
            Section {
            NavigationLink {
                ExternalCallsSettingsView(api: api)
            } label: {
                Label("External Calls Settings", systemImage: "phone.badge.waveform")
            }
            .disabled(!api.accessAllowed)
            .accessibilityIdentifier("students.funCalls")
            }
            Section {
            NavigationLink {
                OrbitAllowedCallersView(api: api)
            } label: {
                Label("Allowed Callers", systemImage: "person.crop.circle.badge.checkmark")
            }
            .disabled(!api.accessAllowed)
            }
        }
        .scrollContentBackground(.hidden)
        .background(StudentPalette.background)
        .navigationTitle("Orbit")
        .navigationBarTitleDisplayMode(.inline)
    }
}
