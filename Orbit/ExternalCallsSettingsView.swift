import SwiftUI

struct ExternalCallsSettingsView: View {
    @ObservedObject var api: ServerAPI
    @StateObject private var state = OrbitAllowedCallersState()
    @Environment(\.scenePhase) private var phase
    var body: some View {
        List {
            if api.accessAllowed {
                OrbitIncomingOverrideCard(api: api, state: state)
                Section {
                    NavigationLink { FunCallsWorkspaceView(api: api) } label: {
                        Label("Fun calls", systemImage: "phone.fill")
                    }
                }
                if let error = state.error { Text(error).foregroundStyle(.orange) }
            }
        }.navigationTitle("External Calls Settings").navigationBarTitleDisplayMode(.inline)
            .task(id: "\(api.latestReportsContext)|\(api.accessAllowed)|\(phase == .active)") {
                guard api.accessAllowed, phase == .active else { return }
                await state.load { try await api.allowedCallers() }
                while !Task.isCancelled, api.accessAllowed, phase == .active {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    await state.load { try await api.allowedCallers() }
                }
            }
            .refreshable { if api.accessAllowed { await state.load { try await api.allowedCallers() } } }
            .onChange(of: api.latestReportsContext) { _, _ in state.clear() }
            .onChange(of: api.accessAllowed) { _, allowed in if !allowed { state.clear() } }
    }
}
