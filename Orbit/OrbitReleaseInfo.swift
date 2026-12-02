import SwiftUI

struct OrbitBuildInfo: Equatable {
    let version: String
    let build: String
    init(info: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        func value(_ key: String) -> String {
            guard let text = info[key] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Unavailable" }
            return text
        }
        version = value("CFBundleShortVersionString"); build = value("CFBundleVersion")
    }
    var label: String { "Version \(version) · Build \(build)" }
}

struct OrbitChangelogEntry: Identifiable {
    let id: String
    let title: String
    let changes: [String]
    static let entries: [Self] = [
        .init(id: "2026-12-cleaner-controls", title: "Cleaner controls and steadier reports", changes: [
            "Tools now has icons, and AI settings are in the toolbar.",
            "The original subscriber details return for both delivery channels.",
            "Routine Home and phone captions and the removed Padel WhatsApp status are hidden.",
            "Phone controls retain verified status during polling. Pairing is disabled while connected.",
            "PDF previews use direct navigation and a stable preview container.",
            "Automatic report refresh pauses from 4 PM until 2 PM Cairo time. Manual refresh remains available."
        ]),
        .init(id: "2026-12-tools-and-sms", title: "Simpler contacts and tools", changes: [
            "Compact contact rows return, with fewer explanatory captions.",
            "PM2, Docker, phone controls and server traffic are grouped under Tools.",
            "SMS controls support reviewed text messages and daily reports. Production SMS stays off until separately approved.",
            "Internet check history includes the reason and dialed number.",
            "WhatsApp window status is shown once per contact. Custom notices are labeled AI reply messages."
        ]),
        .init(id: "2026-12-classera-channels", title: "WhatsApp and SMS subscribers", changes: [
            "Separate WhatsApp and SMS sections reuse the same contact names, numbers and class assignments.",
            "Move one class’s report delivery between channels with a confirmed, atomic change. Both channels cannot be selected together.",
            "SMS moves use one consent and number-ownership review, with no checkboxes. Production SMS remains off until separately approved.",
            "Delivery history and class assignment have their own entries. Calls has been removed from Classera student details.",
            "Recent subscriber screens stay available through brief app switches. Manual refresh and post-edit verification remain available."
        ]),
        .init(id: "2026-11-session-read-cache", title: "Faster navigation and quieter loading", changes: [
            "Classera students and the default key-usage summary preload after unlocking, without delaying Home or starting voice, reports or messages.",
            "Reopening student directories, usage filters, delivery pages and Downloads reuses recent read-only data instead of starting from an empty screen.",
            "Manual refresh and post-edit verification still fetch current data. Delivery polling and WhatsApp window validation remain in place.",
            "Session caches stay in memory and are cleared on a real lock, sign-out or connection change. Brief app switches preserve recent snapshots."
        ]),
        .init(id: "2026-11-optout-removal-key-tags", title: "Opted-out cleanup and key labels", changes: [
            "Remove a Classera profile only after every subscription is opted out. Delivery history and administrator restrictions remain saved.",
            "The directory refreshes after a successful removal so an old cached row cannot return.",
            "Gemini Monitor shows existing key names and project tags, verified Classera configuration, and recorded Classera usage over 30 days.",
            "Keys and fingerprints stay on Ubuntu. Other service usage is not inferred from Classera records."
        ]),
        .init(id: "2026-11-classera-one-class", title: "Class limits and student-owned opt-out", changes: [
            "Classera defaults to one active or paused class per student, with a confirmed administrator override for selected students.",
            "Students control opt-out. Classera administrators use Suspend/Resume rather than removing subscriptions or profiles.",
            "Existing subscriptions are preserved when removing an override. Accounts already above the limit are flagged for review.",
            "AI and No AI choices remain separate from administrator suspension. New class-limit controls require verified server enforcement."
        ]),
        .init(id: "2026-11-refresh-and-pause", title: "Quieter refresh and clearer subscription controls", changes: [
            "Brief app switches reuse recent read-only data during the same unlocked session. Manual refresh still fetches new data.",
            "Classera pull-to-refresh owns its request, avoiding false connection errors when the pull gesture is cancelled.",
            "Subscription choices are AI and No AI. Paused means the student paused reports; Suspended is an administrator restriction.",
            "Existing restrictions and AI preferences are preserved. App lock, connection changes and pending-action verification still invalidate or recheck data."
        ]),
        .init(id: "2026-11-student-delivery-status", title: "Student filters and AI requests", changes: [
            "Opted-out students have their own filter and explicit class labels. Suspended students appear last in the same list.",
            "Delivery history separates recorded attempt times from status updates using local twelve-hour dates and times.",
            "AI analysis button requests are separate from subscription preferences and delivery. Older missing evidence remains Unknown.",
            "Opted out and Paused class subscriptions retain their original status and AI preference during unrelated edits. Button tracking requires the server audit installation."
        ]),
        .init(id: "2026-11-report-administration", title: "Classera report administration", changes: [
            "Report settings with selected-class AI/No-AI previews and atomic updates, preserving paused subscriptions and unfinished signups.",
            "Queue one notice for the next new class-wide report. Open windows use plaintext; closed or unknown windows require an approved classera_wa_notice template.",
            "Saved request identities, read-only recovery and explicit cancellation prevent silent duplicate actions after a timeout.",
            "Verified class-ready template support reuses the existing Opt-in signup flow. Server installation and explicit class enablement are required."
        ]),
        .init(id: "2026-11-navigation-monitoring", title: "Workspace navigation and delivery history", changes: [
            "Home’s Students shortcut selects the existing Students tab instead of opening a second directory.",
            "Workspace destinations use stable navigation routes; refreshing cancellation no longer leaves the Classera directory loading.",
            "Report history can show an explicit full date from the report title, with its source labelled.",
            "Daily report statistics explain missing historical recipient totals without inventing delivery rates.",
            "Waiting lists show classes with waiting students. Invitation sending still requires verified server setup."
        ]),
        .init(id: "4.1.0", title: "Navigation and student status", changes: [
            "Compact blue/graphite styling, flatter workspace links and dense student rows.",
            "Visible version/build information and an offline in-app changelog.",
            "Keep the current tab and page through app switching and unlocking, with the existing app lock and API authorization guards.",
            "Separate WhatsApp open, closed and unknown states; show window loading, errors and a manual retry. Missing evidence never permits sending."
        ]),
        .init(id: "4.0-reports", title: "Last observed Classera reports", changes: [
            "Separate 12F and 12E report cards with recorded timestamps and loading, partial and unavailable states."
        ]),
        .init(id: "4.0-usage", title: "AI Key Usage", changes: [
            "Read-only Classera Gemini usage, friendly key labels, daily charts and class/period filters.",
            "Delivery-status refresh and twelve-hour window closing clocks."
        ])
    ]
}

struct OrbitVersionLink: View {
    private let info = OrbitBuildInfo()
    var body: some View {
        NavigationLink { OrbitChangelogView() } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(info.label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                Spacer()
                Text("What’s new").font(.caption.weight(.medium))
                Image(systemName: "chevron.right").font(.caption)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("orbit.version")
    }
}

struct OrbitChangelogView: View {
    private let info = OrbitBuildInfo()
    var body: some View {
        List {
            Section {
                LabeledContent("App", value: "Orbit")
                LabeledContent("Version", value: info.version)
                LabeledContent("Build", value: info.build)
            }
            ForEach(OrbitChangelogEntry.entries) { entry in
                Section(entry.title) {
                    ForEach(entry.changes, id: \.self) { change in Text(change).font(.subheadline) }
                }
            }
        }.scrollContentBackground(.hidden).background(Brand.background)
            .navigationTitle("What’s new").navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("orbit.changelog")
    }
}

