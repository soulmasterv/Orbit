import SwiftUI

struct CompactWorkspaceRow: View {
    let title: String
    let subtitle: String
    var divider = true
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Brand.muted)
            }.padding(.vertical, 14).frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
        }.padding(.horizontal, 12)
            .background(Brand.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).stroke(Brand.border, lineWidth: 1) }
            .contentShape(Rectangle())
    }
}

struct CompactServicesOverview: View {
    @ObservedObject var api: ServerAPI
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(ServicePage.allCases) { page in
                    NavigationLink { ServiceDetailView(api: api, page: page) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            CompactWorkspaceRow(title: page.title, subtitle: api.serviceSummary(page))
                            StatusBadge(status: api.serviceStatus(page))
                        }
                    }.buttonStyle(.plain)
                }
                SnapshotStamp(date: api.servicesUpdatedAt, failed: api.servicesError != nil)
                if let error = api.servicesError { Text(error).font(.caption).foregroundStyle(.orange) }
            }.padding(16)
        }.background(Brand.background).navigationTitle("Services").navigationBarTitleDisplayMode(.inline)
            .task { await api.ensureServicesFresh() }.refreshable { await api.loadServices() }
    }
}

struct OrbitToolsView: View {
    @ObservedObject var api: ServerAPI
    let requestCommand: (PendingCommand) -> Void
    var body: some View {
        List {
            NavigationLink { ProcessesView(api: api, requestCommand: requestCommand) } label: { Label("PM2", systemImage: "terminal") }
            NavigationLink { ContainersView(api: api, requestCommand: requestCommand) } label: { Label("Docker", systemImage: "shippingbox") }
            NavigationLink { OrbitPhonePilotView(api: api) } label: { Label("Phone controls", systemImage: "iphone") }
            NavigationLink { JarvisView(api: api) } label: { Label("JARVIS", systemImage: "waveform") }
            NavigationLink { DownloadsView(api: api) } label: { Label("Downloads", systemImage: "folder") }
            NavigationLink { CompactServicesOverview(api: api) } label: { Label("Services", systemImage: "server.rack") }
            NavigationLink { AIKeyUsageView(api: api) } label: { Label("AI Key Usage", systemImage: "key") }
            NavigationLink { VnStatView(api: api) } label: { Label("Server traffic", systemImage: "chart.bar.xaxis") }
        }.navigationTitle("Tools")
    }
}
