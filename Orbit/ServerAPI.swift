import Foundation
import Combine
import UIKit

enum ConnectionState: Equatable {
    case notConfigured, connecting, connected, unreachable, unauthorized, incompatible
    var title: String {
        switch self {
        case .notConfigured: return "Setup needed"
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .unreachable: return "Connection lost"
        case .unauthorized: return "Authentication needed"
        case .incompatible: return "Response unavailable"
        }
    }
}

enum ServerAction: String, CaseIterable {
    case start, restart, stop
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .start: return "play.fill"
        case .restart: return "arrow.clockwise"
        case .stop: return "stop.fill"
        }
    }
}

// Never forward bearer credentials through an HTTP redirect.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class ServerAPI: ObservableObject {
    static let defaultBaseURL = "https://control.admin-ai.site"
    static let fallbackBaseURL = "https://ubuntu-lts.tail341977.ts.net/server-control"
    @Published private(set) var dashboard: DashboardResponse?
    @Published private(set) var loading = false
    @Published private(set) var connection: ConnectionState = .notConfigured
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var errorMessage: String?
    @Published private(set) var actionBusy = false
    @Published private(set) var actionProgress = ""
    @Published var actionError: String?
    @Published var actionNotice: String?
    @Published private(set) var hasSavedToken = false
    @Published private(set) var accessAllowed: Bool
    @Published private(set) var retainsReadSnapshots = false
    @Published private(set) var classeraDirectoryRevision = 0
    @Published private(set) var internetDirectoryRevision = 0
    @Published private(set) var classeraChannelPolicySnapshot: ClasseraChannelPolicySettings?
    private(set) var classeraChannelPolicyContext: UUID?
    func invalidateClasseraDirectorySnapshot() {
        if accessAllowed {
            classeraDirectoryRevision += 1
            waitingCache.clear()
        }
    }
    @Published private(set) var lastNetworkSeconds: Double?
    @Published private(set) var lastDecodeSeconds: Double?
    @Published private(set) var serviceSnapshot: ServiceSnapshot?
    @Published private(set) var servicesLoading = false
    @Published private(set) var servicesError: String?
    @Published private(set) var servicesUpdatedAt: Date?
    @Published private(set) var latestReportsContext = UUID()

    private var phonePilotGeneration = 0
    private var phonePilotRefreshed: Date?
    private var phonePilotContext: UUID?
    private var phonePilotEpoch: Int?
    private var phonePilotBase: String?
    private let session: URLSession
    private let tokenProvider: () -> String
    private let authorize: (String) async throws -> Void
    private let phonePilotIsForeground: () -> Bool
    let library: HomelabStore
    private let defaults: UserDefaults
    private var previewMode = false
    private var dashboardRefresh: Task<Void, Never>?
    private var servicesRefresh: Task<Void, Never>?
    private var refreshGeneration = 0
    private var servicesGeneration = 0
    private let snapshotStore: DashboardSnapshotStore?
    private var fallbackUntil: Date?
    private var needsVerification = false
    private var noticeTask: Task<Void, Never>?
    private var logRequests: [LogTarget: Task<LogSnapshot, Error>] = [:]
    private var logSnapshots: [LogTarget: LogSnapshot] = [:]
    private var logGeneration = 0
    private var classeraRecipients: [String: [String]] = [:]
    private var studentsAccessGeneration = 0
    private var dashboardFreshness = ReadSnapshotFreshness()
    private var servicesFreshness = ReadSnapshotFreshness()
    // Owned by the authenticated app session, rather than a transient destination.
    lazy var classeraDirectoryStore = ClasseraDirectoryStore()
    lazy var keyUsageStore = AIKeyUsageStore()
    lazy var latestReportsStore = LatestClasseraReportsStore()
    let downloadsCache = ScreenSnapshotCache<OrbitDownloadsResponse>()
    let waitingCache = ScreenSnapshotCache<ClasseraWaitingResponse>()
    let deliveryHistoryCache = ScreenSnapshotCache<ClasseraHistoryResponse>()
    let deliveryStatisticsCache = ScreenSnapshotCache<ClasseraStatisticsResponse>()
    private var preloadTask: Task<Void, Never>?
    private var preloadContext: UUID?
    private final class SchoolReader {
        weak var store: StudentsStore?
        init(_ store: StudentsStore) { self.store = store }
    }
    private var schoolReaders: [SchoolReader] = []
    func registerSchoolReader(_ store: StudentsStore) {
        schoolReaders.removeAll { $0.store == nil }
        schoolReaders.append(SchoolReader(store))
    }

    private func suspendScreenReads(preservingSnapshots: Bool) {
        preloadTask?.cancel(); preloadTask = nil
        classeraDirectoryStore.clear(removeSnapshot: !preservingSnapshots)
        keyUsageStore.clear(preserveSnapshot: preservingSnapshots)
        latestReportsStore.clear(preserveSnapshot: preservingSnapshots)
        schoolReaders.removeAll { $0.store == nil }
        for reader in schoolReaders {
            reader.store?.suspend(clear: !preservingSnapshots, preserveVerification: preservingSnapshots)
        }
        if !preservingSnapshots {
            preloadContext = nil
            classeraChannelPolicySnapshot = nil; classeraChannelPolicyContext = nil
            downloadsCache.clear(); waitingCache.clear()
            deliveryHistoryCache.clear(); deliveryStatisticsCache.clear()
        }
    }

    func preloadCommonScreens() async {
        guard accessAllowed, hasSavedToken, !previewMode, !Task.isCancelled else { return }
        if let preloadTask { await preloadTask.value; return }
        let context = latestReportsContext
        guard preloadContext != context else { return }
        let task = Task { @MainActor in
            async let directory: Void = self.classeraDirectoryStore.refresh(api: self, automatic: true)
            async let latestReports: Void = self.latestReportsStore.loadIfNeeded(context: context) { try await self.latestClasseraReports() }
            // Do not replace an analytics filter the user has already opened.
            if self.keyUsageStore.snapshot == nil && !self.keyUsageStore.loading {
                await self.keyUsageStore.load(api: self, days: 7, className: "All", automatic: true)
            }
            await (directory, latestReports)
            guard self.accessAllowed, self.latestReportsContext == context, !Task.isCancelled else { return }
            self.preloadContext = context
            self.preloadTask = nil
        }
        preloadTask = task
        await task.value
    }

    init(session: URLSession? = nil, defaults: UserDefaults = .standard,
         accessAllowed: Bool = true, snapshotStore: DashboardSnapshotStore? = nil,
         tokenProvider: @escaping () -> String = { KeychainManager.load() },
         authorize: @escaping (String) async throws -> Void = { reason in
             try await DeviceAuthorization.authorize(reason: reason)
         }, phonePilotIsForeground: @escaping () -> Bool = { UIApplication.shared.applicationState == .active }) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        self.session = session ?? URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        self.defaults = defaults
        self.library = HomelabStore(defaults: defaults)
        self.tokenProvider = tokenProvider
        self.authorize = authorize
        self.phonePilotIsForeground = phonePilotIsForeground
        self.accessAllowed = accessAllowed
        self.snapshotStore = snapshotStore
        hasSavedToken = !tokenProvider().isEmpty
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-preview") {
            previewMode = true
            dashboard = PreviewFixtures.dashboard
            connection = .connected
            hasSavedToken = true
            lastUpdated = Date()
        }
        #endif
    }

    var baseURL: String {
        let saved = defaults.string(forKey: "serverURL")
        return saved == Self.fallbackBaseURL ? Self.defaultBaseURL : (saved ?? Self.defaultBaseURL)
    }
    var activeBaseURL: String { fallbackUntil.map { $0 > Date() } == true ? Self.fallbackBaseURL : baseURL }
    var canControl: Bool { accessAllowed && !needsVerification && connection == .connected && !loading && !actionBusy && hasSavedToken }
    var hasNotice: Bool { errorMessage != nil || actionNotice != nil }

    func setAccessAllowed(_ allowed: Bool, preservingSession: Bool = false) {
        guard accessAllowed != allowed else {
            // A real lock can expire while access is already suspended in background.
            if !allowed && !preservingSession && retainsReadSnapshots {
                retainsReadSnapshots = false; latestReportsContext = UUID(); needsVerification = true
                suspendScreenReads(preservingSnapshots: false)
            }
            return
        }
        retainsReadSnapshots = !allowed && preservingSession
        accessAllowed = allowed
        if !allowed {
            suspendScreenReads(preservingSnapshots: preservingSession)
            if !preservingSession { latestReportsContext = UUID() }
            studentsAccessGeneration += 1
            if !preservingSession || !hasFreshDashboard() { needsVerification = true }
            classeraRecipients.removeAll()
            refreshGeneration += 1
            servicesGeneration += 1
            logGeneration += 1
            dashboardRefresh?.cancel()
            servicesRefresh?.cancel()
            logRequests.values.forEach { $0.cancel() }
            logRequests.removeAll()
            dashboardRefresh = nil
            servicesRefresh = nil
            loading = false
            servicesLoading = false
            if dashboard == nil && connection == .connecting { connection = .notConfigured }
        } else if dashboard == nil && !tokenProvider().isEmpty, let saved = snapshotStore?.read(baseURL: baseURL) {
            dashboard = saved.dashboard
            lastUpdated = saved.updatedAt
            // A disk snapshot is useful immediately, but must be verified before controls unlock.
            connection = .connecting
        }
    }

    static func validatedBaseURL(_ value: String) throws -> URL {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: clean), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil, let url = components.url,
              components.path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }),
              components.port.map({ (1...65535).contains($0) }) ?? true else {
            throw APIError.message("Use an HTTPS server URL without credentials, query parameters or fragments.")
        }
        return url
    }

    func saveConnection(url: String, replacementToken: String) throws {
        guard !loading && !actionBusy else { throw APIError.message("Wait for the current request to finish.") }
        let valid = try Self.validatedBaseURL(url)
        let cleanToken = replacementToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty { try KeychainManager.save(token: cleanToken) }
        defaults.set(valid.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")), forKey: "serverURL")
        resetSecondaryRequests()
        hasSavedToken = !tokenProvider().isEmpty
        dashboard = nil
        lastUpdated = nil
        errorMessage = nil
        actionNotice = nil
        connection = .notConfigured
        fallbackUntil = nil
        snapshotStore?.clear()
        serviceSnapshot = nil
        logSnapshots.removeAll()
        servicesUpdatedAt = nil
        servicesError = nil
    }

    func removeToken() throws {
        guard !loading && !actionBusy else { throw APIError.message("Wait for the current request to finish.") }
        try KeychainManager.delete()
        resetSecondaryRequests()
        hasSavedToken = false
        dashboard = nil
        lastUpdated = nil
        errorMessage = nil
        actionNotice = nil
        connection = .notConfigured
        snapshotStore?.clear()
        serviceSnapshot = nil
        logSnapshots.removeAll()
        servicesUpdatedAt = nil
        servicesError = nil
    }

    // Preserve the original API routes and camelCase models.
    func request(path: String, method: String = "GET", authenticated: Bool = true, endpoint: String? = nil) throws -> URLRequest {
        guard accessAllowed else { throw CancellationError() }
        let base = try Self.validatedBaseURL(endpoint ?? activeBaseURL)
        let clean = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard path.hasPrefix("/api/"), let url = URL(string: clean + path) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = method == "GET" ? 6 : 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authenticated {
            let token = tokenProvider()
            guard !token.isEmpty else { throw APIError.message("Add your server token in Settings to connect.") }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func isConnectivityFailure(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                .networkConnectionLost, .notConnectedToInternet].contains(error.code)
    }

    // Only safe GETs can fail over. A POST is never repeated: it may already have executed.
    private func get(path: String, authenticated: Bool = true) async throws -> (Data, URLResponse) {
        let endpoint = activeBaseURL
        do {
            return try await session.data(for: request(path: path, authenticated: authenticated, endpoint: endpoint))
        } catch {
            guard accessAllowed && !Task.isCancelled && Self.isConnectivityFailure(error), endpoint == Self.defaultBaseURL else { throw error }
            let result = try await session.data(for: request(path: path, authenticated: authenticated, endpoint: Self.fallbackBaseURL))
            // Pin a reachable fallback for five minutes instead of flapping between hosts.
            if let http = result.1 as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                fallbackUntil = Date().addingTimeInterval(300)
            }
            return result
        }
    }

    func loadDashboard() async {
        guard !previewMode && accessAllowed else { return }
        if let refresh = dashboardRefresh {
            await refresh.value
            return
        }
        guard !Task.isCancelled else { return }
        hasSavedToken = !tokenProvider().isEmpty
        guard hasSavedToken else {
            connection = .notConfigured
            errorMessage = "Add your server token in Settings."
            return
        }
        loading = true
        refreshGeneration += 1
        let generation = refreshGeneration
        // ServerAPI owns this unstructured task. Leaving a tab or cancelling a
        // refreshable waiter must not cancel the shared URLSession request.
        let refresh = Task { @MainActor in
            await self.refreshDashboard(generation: generation)
            if generation == self.refreshGeneration {
                self.loading = false
                self.dashboardRefresh = nil
            }
        }
        dashboardRefresh = refresh
        await refresh.value
    }

    private func refreshDashboard(generation: Int) async {
        let previousConnection = connection
        let previousError = errorMessage
        if dashboard == nil { connection = .connecting }
        do {
            let start = Date()
            let (data, response) = try await get(path: "/api/dashboard")
            guard accessAllowed && generation == refreshGeneration else { return }
            let received = Date()
            try validate(response)
            let snapshot = try JSONDecoder().decode(DashboardResponse.self, from: data)
            dashboard = snapshot
            lastUpdated = Date()
            dashboardFreshness.record(context: latestReportsContext)
            lastNetworkSeconds = received.timeIntervalSince(start)
            lastDecodeSeconds = Date().timeIntervalSince(received)
            connection = .connected
            needsVerification = false
            errorMessage = nil
            snapshotStore?.save(SavedDashboard(baseURL: baseURL, dashboard: snapshot, updatedAt: lastUpdated!))
        } catch {
            guard accessAllowed && generation == refreshGeneration else { return }
            if Self.isRefreshCancellation(error) {
                connection = previousConnection
                errorMessage = previousError
                return
            }
            if let httpError = error as? HTTPFailure, [401, 403].contains(httpError.status) {
                connection = .unauthorized
            } else if error is DecodingError {
                connection = .incompatible
            } else {
                connection = .unreachable
            }
            errorMessage = friendly(error)
        }
    }

    func refreshAll() async {
        async let dashboard: Void = loadDashboard()
        async let services: Void = loadServices()
        _ = await (dashboard, services)
    }
    private func hasFreshDashboard(at now: ContinuousClock.Instant = .now) -> Bool {
        dashboard != nil && hasSavedToken && connection == .connected && !needsVerification &&
            dashboardFreshness.isFresh(context: latestReportsContext, at: now)
    }
    func refreshIfNeeded(at now: ContinuousClock.Instant = .now) async {
        guard accessAllowed else { return }
        hasSavedToken = !tokenProvider().isEmpty
        async let dashboard: Void = ensureDashboardFresh(at: now)
        async let services: Void = ensureServicesFresh(at: now)
        _ = await (dashboard, services)
    }
    private func ensureDashboardFresh(at now: ContinuousClock.Instant) async {
        if !hasFreshDashboard(at: now) { await loadDashboard() }
    }
    func ensureServicesFresh(at now: ContinuousClock.Instant = .now) async {
        guard !servicesFreshness.isFresh(context: latestReportsContext, at: now) else { return }
        await loadServices()
    }
    func loadServices() async {
        guard !previewMode && accessAllowed && !tokenProvider().isEmpty else { return }
        if let refresh = servicesRefresh { await refresh.value; return }
        guard !Task.isCancelled else { return }
        servicesGeneration += 1
        let generation = servicesGeneration
        servicesLoading = true
        let refresh = Task { @MainActor in
            defer {
                if generation == self.servicesGeneration {
                    self.servicesLoading = false
                    self.servicesRefresh = nil
                }
            }
            do {
                let (data, response) = try await self.get(path: "/api/services")
                guard self.accessAllowed && generation == self.servicesGeneration else { return }
                try self.validate(response)
                self.serviceSnapshot = try JSONDecoder().decode(ServiceSnapshot.self, from: data)
                self.servicesUpdatedAt = Date()
                self.servicesFreshness.record(context: self.latestReportsContext)
                self.servicesError = nil
            } catch {
                guard self.accessAllowed && generation == self.servicesGeneration && !Self.isRefreshCancellation(error) else { return }
                if let http = error as? HTTPFailure, http.status == 404 || http.status == 501 {
                    self.servicesError = "Service integrations are not connected yet. A compatible Orbit backend update is needed."
                } else { self.servicesError = self.friendly(error) }
            }
        }
        servicesRefresh = refresh
        await refresh.value
    }

    func cachedLogs(_ target: LogTarget) -> LogSnapshot? { logSnapshots[target] }
    private func resetSecondaryRequests() {
        suspendScreenReads(preservingSnapshots: false)
        latestReportsContext = UUID()
        studentsAccessGeneration += 1
        classeraRecipients.removeAll()
        servicesGeneration += 1
        logGeneration += 1
        servicesRefresh?.cancel()
        servicesRefresh = nil
        servicesLoading = false
        logRequests.values.forEach { $0.cancel() }
        logRequests.removeAll()
    }
    func loadLogs(_ target: LogTarget) async throws -> LogSnapshot {
        guard accessAllowed && !Task.isCancelled else { throw CancellationError() }
        if let task = logRequests[target] { return try await task.value }
        let generation = logGeneration
        let task = Task { @MainActor in
            let (data, response) = try await self.get(path: target.path)
            guard self.accessAllowed && generation == self.logGeneration else { throw CancellationError() }
            try self.validate(response)
            guard data.count <= 1_048_576 else { throw APIError.message("Log response is too large.") }
            let decoded = try JSONDecoder().decode(LogSnapshot.self, from: data)
            var ids = Set<String>()
            let lines = decoded.lines.suffix(500).filter { ["stdout", "stderr"].contains($0.stream) && ids.insert($0.id).inserted }.map {
                LogLine(id: $0.id, stream: $0.stream, text: LogPrivacy.redact($0.text), timestamp: $0.timestamp)
            }
            return LogSnapshot(lines: lines, truncated: decoded.truncated == true || decoded.lines.count > 500, fetchedAt: decoded.fetchedAt)
        }
        logRequests[target] = task
        defer { if generation == logGeneration { logRequests[target] = nil } }
        let result = try await task.value
        guard accessAllowed && generation == logGeneration else { throw CancellationError() }
        if logSnapshots.count >= 8 && logSnapshots[target] == nil { logSnapshots.removeAll() }
        logSnapshots[target] = result
        return result
    }

    func serviceAction(_ action: ServiceCommand) async {
        guard !actionBusy else { return }

        let permitted: Bool

        switch action.kind {
        case .testGeminiKey:
            permitted =
                (1...1000).map { "key-\($0)" }.contains(action.id)
                && serviceSnapshot?.gemini?.contains {
                    $0.id == action.id && $0.canTest == true
                } == true

        case .fireClasseraReport:
            permitted =
                (1...3).map { "classera-\($0)" }.contains(action.id)
                && serviceSnapshot?.classera?.contains {
                    $0.id == action.id && $0.canFire == true
                } == true

        case .forceFireClasseraReport, .forceOneClasseraReport:
            permitted =
                (1...3).map { "classera-\($0)" }.contains(action.id)
                && serviceSnapshot?.classera?.contains {
                    $0.id == action.id && $0.canForceFire == true
                } == true
        }

        guard permitted && servicesError == nil && !servicesLoading else {
            actionError = "This control is not available from your server."
            return
        }

        var body: Data?
        if action.kind == .forceOneClasseraReport {
            do {
                let recipient = try ClasseraRecipientValidation.number(action.recipient ?? "")
                guard classeraRecipients[action.id]?.contains(recipient) == true else {
                    throw APIError.message("Select a configured recipient. Reopen the picker to check the current list.")
                }
                body = try JSONEncoder().encode(ClasseraForceOnePayload(recipient: recipient))
            } catch { actionError = friendly(error); return }
        }

        let id: String

        do {
            id = try Self.encodedContainerName(action.id)
        } catch {
            actionError = friendly(error)
            return
        }

        let path: String
        let authorizationReason: String
        let activityTitle: String

        switch action.kind {
        case .testGeminiKey:
            path = "/api/services/gemini/\(id)/test"
            authorizationReason = "Test \(action.name) through your server."
            activityTitle = "Key test for \(action.name)"

        case .fireClasseraReport:
            path = "/api/services/classera/\(id)/fire"
            authorizationReason = "Send the current Classera WhatsApp report for \(action.name)."
            activityTitle = "Report request for \(action.name)"

        case .forceFireClasseraReport:
            path = "/api/services/classera/\(id)/force-fire"
            authorizationReason = "Force-send the Classera WhatsApp report for \(action.name), bypassing the delivery guard for this run."
            activityTitle = "Forced report request for \(action.name)"
        case .forceOneClasseraReport:
            path = "/api/services/classera/\(id)/force-one"
            authorizationReason = "Force-send the \(action.name) report to ONE PERSON ONLY: \(action.recipient ?? "")."
            activityTitle = "One-person report request for \(action.name)"
        }

        await performAction(
            path: path,
            name: action.name,
            action: .start,
            authorizationReason: authorizationReason,
            refreshServices: true,
            activityTitle: activityTitle,
            body: body
        )
    }

    private func classeraPath(_ id: String) throws -> String {
        guard (1...3).map({ "classera-\($0)" }).contains(id),
              serviceSnapshot?.classera?.contains(where: { $0.id == id }) == true else {
            throw APIError.message("This Classera instance is not in the verified service snapshot.")
        }
        return "/api/services/classera/\(id)"
    }

    func loadClasseraRecipients(id: String) async throws -> [String] {
        let path = try classeraPath(id)
        let generation = refreshGeneration
        classeraRecipients[id] = nil
        let (data, response) = try await get(path: path + "/recipients")
        guard accessAllowed && generation == refreshGeneration && !Task.isCancelled else { throw CancellationError() }
        try validate(response)
        let result = try JSONDecoder().decode(ClasseraRecipientsResponse.self, from: data)
        guard result.ok && result.classera == id else { throw APIError.message("The recipient response did not match this Classera instance.") }
        let numbers = result.recipients.isEmpty ? [] : try ClasseraRecipientValidation.list(result.recipients)
        classeraRecipients[id] = numbers
        return numbers
    }

    func saveClasseraRecipients(id: String, recipients: [String]) async throws {
        let path = try classeraPath(id)
        let numbers = try ClasseraRecipientValidation.list(recipients)
        guard !previewMode && canControl && servicesError == nil && !servicesLoading else {
            throw APIError.message("Refresh and reconnect before saving recipients.")
        }
        actionBusy = true
        actionProgress = "Saving recipients…"
        defer { actionBusy = false; actionProgress = "" }
        let generation = refreshGeneration
        try await authorize("Change the WhatsApp recipients for \(id).")
        guard accessAllowed && generation == refreshGeneration && !Task.isCancelled else { throw CancellationError() }
        var command = try request(path: path + "/recipients", method: "PUT")
        command.setValue("application/json", forHTTPHeaderField: "Content-Type")
        command.httpBody = try JSONEncoder().encode(ClasseraRecipientsPayload(recipients: numbers))
        // Mutations go directly to URLSession once, without GET failover or retries.
        let (data, response) = try await session.data(for: command)
        guard accessAllowed && generation == refreshGeneration else { throw CancellationError() }
        try validate(response)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["ok"] as? Bool == false {
            throw APIError.message("The server declined the recipient changes.")
        }
        classeraRecipients[id] = numbers
        await loadServices()
    }

    // Classera is the owner-only Orbit database, never the separate Students X-API-Key origin.
    private func classeraDirectoryData(path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
        guard accessAllowed && !previewMode && !Task.isCancelled else { throw CancellationError() }
        let epoch = studentsAccessGeneration
        var command = try request(path: path, method: method, endpoint: baseURL)
        if let body { command.httpBody = body; command.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: command) }
        catch {
            if method != "GET" { throw ClasseraDirectoryFailure.uncertain }
            if Self.isRefreshCancellation(error) || Task.isCancelled { throw CancellationError() }
            throw APIError.message("Classera could not be reached. Check the connection and retry.")
        }
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else {
            if method != "GET" { throw ClasseraDirectoryFailure.uncertain }
            throw CancellationError()
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.message("Classera returned an invalid response.") }
        if method == "POST" && path.hasSuffix("/messaging"), (400..<500).contains(http.statusCode),
           let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = body["error"] as? String,
           ["window_closed","student_not_eligible","unauthorized","owner_not_permitted","invalid_request","issuance_throttled","window_unavailable","provider_unavailable"].contains(code) {
            throw ClasseraTextRejection(code: code)
        }
        switch http.statusCode {
        case 200: return data
        case 403 where (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String == "student_consent_required":
            throw APIError.message("This Classera profile is not fully opted out and cannot be removed. Reload its current status.")
        case 409 where (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String == "subscription_limit_reached":
            throw APIError.message("One class per student, including paused classes. Enable the administrator override to add another class.")
        case 401, 403: throw APIError.message("Owner authentication failed. Check the Orbit connection in Settings.")
        case 409: throw ClasseraDirectoryFailure.conflict
        case 404, 501: throw APIError.message("The Classera directory API is not available on this server.")
        case 422: throw APIError.message("Check the student name, international phone number, class and AI preference.")
        default:
            if method != "GET" { throw ClasseraDirectoryFailure.uncertain }
            throw APIError.message("The Classera database is temporarily unavailable.")
        }
    }
    func loadClasseraDirectory() async throws -> [ClasseraStudent] {
        let data = try await classeraDirectoryData(path: "/api/classera-students")
        guard let result = try? JSONDecoder().decode(ClasseraDirectoryResponse.self, from: data), result.version == 1 else {
            throw APIError.message("The Classera directory response is incompatible.")
        }
        return result.students
    }
    func classeraSMSDirectory() async throws -> ClasseraSMSDirectory {
        let data = try await classeraChannelData("/api/classera/sms/subscribers")
        let value = try JSONDecoder().decode(ClasseraSMSDirectory.self, from: data)
        guard value.version == 1 else { throw ClasseraDirectoryFailure.uncertain }
        return value
    }
    func classeraSMSHistory() async throws -> ClasseraSMSHistoryResponse {
        let data = try await classeraChannelData("/api/classera/sms")
        let value = try JSONDecoder().decode(ClasseraSMSHistoryResponse.self, from: data)
        guard value.version == 1 else { throw ClasseraDirectoryFailure.uncertain }
        return value
    }
    private func classeraChannelData(_ path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
        guard accessAllowed, !previewMode, !Task.isCancelled else { throw CancellationError() }
        let context = latestReportsContext, epoch = studentsAccessGeneration
        let result: (Data, URLResponse)
        do {
            if method == "GET" { result = try await get(path: path) }
            else {
                var command = try request(path: path, method: method)
                command.httpBody = body; command.setValue("application/json", forHTTPHeaderField: "Content-Type")
                result = try await session.data(for: command)
            }
        } catch { if method != "GET" { throw ClasseraDirectoryFailure.uncertain }; throw error }
        guard accessAllowed, context == latestReportsContext, epoch == studentsAccessGeneration, !Task.isCancelled else {
            if method == "GET" { throw CancellationError() }
            throw ClasseraDirectoryFailure.uncertain
        }
        guard let response = result.1 as? HTTPURLResponse else { throw ClasseraDirectoryFailure.uncertain }
        if response.statusCode == 409 {
            // Preserve the manual-SMS API's machine-readable rejection code.
            // Other Classera endpoints retain their existing conflict behavior.
            if method == "POST", path.hasSuffix("/manual") {
                struct ErrorBody: Decodable { let error: String? }
                let detail = (try? JSONDecoder().decode(ErrorBody.self, from: result.0))?.error
                throw HTTPFailure(status: 409, detail: detail)
            }
            throw ClasseraDirectoryFailure.conflict
        }
        guard response.statusCode == 200 else { throw HTTPFailure(status: response.statusCode) }
        return result.0
    }
    func classeraChannelDirectory() async throws -> ClasseraSMSDirectory {
        let data: Data
        do { data = try await classeraChannelData("/api/classera/sms/subscribers/channels") }
        catch let failure as HTTPFailure where [404,405,410,422,501].contains(failure.status) {
            return try await classeraSMSDirectory()
        }
        let value = try JSONDecoder().decode(ClasseraSMSDirectory.self, from: data)
        guard value.version == 1 else { throw ClasseraDirectoryFailure.uncertain }
        // Older servers may answer the newer path with the legacy directory shape.
        // Keep the read-only list usable; channel mutations still require the
        // explicit atomic channel fields and will remain unavailable in the UI.
        if value.exclusive_channels == nil { return value }
        guard value.exclusive_channels == true,
              value.students.allSatisfy({ $0.subscriptions.allSatisfy { $0.channels?.valid == true } }) else { throw ClasseraDirectoryFailure.uncertain }
        return value
    }
    func manualSMSOptions(_ phone: String) async throws -> ManualSMSOptions {
        guard ClasseraPhone.valid(phone) else { throw CancellationError() }
        let data = try await classeraChannelData("/api/classera/sms/subscribers/" + phone + "/manual")
        let result = try JSONDecoder().decode(ManualSMSOptions.self, from: data)
        guard result.version == 1, result.phone == phone else { throw ClasseraDirectoryFailure.uncertain }
        return result
    }
    func personalSMSOutbox() async throws -> PersonalSMSOutbox {
        let value: PersonalSMSOutbox = try await phonePilotRequest("/api/jarvis-phone/sms")
        guard value.version == 1 else { throw ClasseraDirectoryFailure.uncertain }; return value
    }
    func sendPersonalSMS(_ payload: PersonalSMSPayload) async throws -> PersonalSMSReceipt {
        guard canControl, !actionBusy, !Task.isCancelled, OrbitCallerNumber.normalized(payload.phone) == payload.phone else { throw CancellationError() }
        actionBusy = true; defer { actionBusy = false }
        let context = latestReportsContext, epoch = studentsAccessGeneration
        try await authorizeConfirmed("Send this SMS from the JARVIS phone to \(payload.phone).")
        try await DeviceAuthorization.waitForCallForeground(isForeground: phonePilotIsForeground, mayContinue: {
            self.accessAllowed && context == self.latestReportsContext && epoch == self.studentsAccessGeneration && !Task.isCancelled
        })
        let encoded = try JSONEncoder().encode(payload)
        do {
            let value: PersonalSMSReceipt = try await phonePilotRequest("/api/jarvis-phone/sms", method: "POST", body: encoded)
            guard value.id == payload.request_id else { throw ClasseraDirectoryFailure.uncertain }
            return value
        } catch let failure as HTTPFailure where [400,401,403,404,409,422,503].contains(failure.status) {
            throw failure
        } catch { throw ClasseraDirectoryFailure.uncertain }
    }
    func classeraChannelPolicy(force: Bool = false) async throws -> ClasseraChannelPolicySettings {
        if !force, classeraChannelPolicyContext == latestReportsContext, let cached = classeraChannelPolicySnapshot { return cached }
        let data = try await classeraChannelData("/api/classera/channel-policy")
        let value = try JSONDecoder().decode(ClasseraChannelPolicySettings.self, from: data)
        guard value.version == 1, ["whatsapp", "sms"].contains(value.default_channel) else { throw ClasseraDirectoryFailure.uncertain }
        classeraChannelPolicySnapshot = value; classeraChannelPolicyContext = latestReportsContext
        return value
    }
    func classeraBulkOperation(_ id: String) async throws -> ClasseraChannelBulkOperation {
        guard UUID(uuidString: id) != nil else { throw CancellationError() }
        let data = try await classeraChannelData("/api/classera/channel-policy/operations/" + id)
        let value = try JSONDecoder().decode(ClasseraChannelBulkOperation.self, from: data)
        guard value.id == id else { throw ClasseraDirectoryFailure.uncertain }; return value
    }
    func previewClasseraBulkChannel(_ command: ClasseraChannelPolicyCommand) async throws -> ClasseraChannelBulkOperation {
        guard canControl, command.action == "preview" else { throw CancellationError() }
        let data = try await classeraChannelData("/api/classera/channel-policy", method: "POST", body: JSONEncoder().encode(command))
        let value = try JSONDecoder().decode(ClasseraChannelBulkOperation.self, from: data)
        guard value.id == command.request_id else { throw ClasseraDirectoryFailure.uncertain }; return value
    }
    private func confirmedClasseraPolicy(_ command: ClasseraChannelPolicyCommand) async throws -> Data {
        guard canControl, !actionBusy, ["default", "apply"].contains(command.action), !Task.isCancelled else { throw CancellationError() }
        actionBusy = true; defer { actionBusy = false }
        let context = latestReportsContext, epoch = studentsAccessGeneration
        try await authorizeConfirmed(command.action == "default" ? "Change the default channel for future Classera subscriptions." : "Move eligible Classera delivery channels. No messages will be sent.")
        try await DeviceAuthorization.waitForCallForeground(isForeground: phonePilotIsForeground, mayContinue: {
            self.accessAllowed && context == self.latestReportsContext && epoch == self.studentsAccessGeneration && !Task.isCancelled
        })
        return try await classeraChannelData("/api/classera/channel-policy", method: "POST", body: JSONEncoder().encode(command))
    }
    func applyClasseraBulkChannel(_ command: ClasseraChannelPolicyCommand) async throws -> ClasseraChannelBulkOperation {
        let value = try JSONDecoder().decode(ClasseraChannelBulkOperation.self, from: await confirmedClasseraPolicy(command))
        guard value.id == command.operation_id else { throw ClasseraDirectoryFailure.uncertain }; return value
    }
    func saveClasseraChannelPolicy(_ command: ClasseraChannelPolicyCommand) async throws -> ClasseraChannelPolicySettings {
        let value = try JSONDecoder().decode(ClasseraChannelPolicySettings.self, from: await confirmedClasseraPolicy(command))
        guard value.default_channel == command.channel else { throw ClasseraDirectoryFailure.uncertain }
        classeraChannelPolicySnapshot = value; classeraChannelPolicyContext = latestReportsContext
        return value
    }
    func sendManualSMS(_ phone: String, payload: ManualSMSPayload) async throws -> ManualSMSReceipt {
        guard ClasseraPhone.valid(phone), canControl, !actionBusy, !Task.isCancelled else { throw CancellationError() }
        actionBusy = true; defer { actionBusy = false }
        let context = latestReportsContext, epoch = studentsAccessGeneration
        try await authorizeConfirmed("Send this SMS to the selected recipient.")
        try await DeviceAuthorization.waitForCallForeground(isForeground: phonePilotIsForeground, mayContinue: {
            self.accessAllowed && context == self.latestReportsContext && epoch == self.studentsAccessGeneration && !Task.isCancelled
        })
        let data = try await classeraChannelData("/api/classera/sms/subscribers/" + phone + "/manual", method: "POST", body: JSONEncoder().encode(payload))
        let result = try JSONDecoder().decode(ManualSMSReceipt.self, from: data)
        guard result.request_id == payload.request_id else { throw ClasseraDirectoryFailure.uncertain }
        return result
    }
    func forceClasseraSMS(className: String) async throws -> ClasseraSMSForceReceipt {
        guard canControl, !actionBusy, ["12F", "12E"].contains(className) else { throw CancellationError() }
        actionBusy = true; defer { actionBusy = false }
        let context = latestReportsContext, epoch = studentsAccessGeneration
        try await authorizeConfirmed("Force-send today's (className) report to verified SMS subscribers.")
        try await DeviceAuthorization.waitForCallForeground(isForeground: phonePilotIsForeground, mayContinue: {
            self.accessAllowed && context == self.latestReportsContext && epoch == self.studentsAccessGeneration && !Task.isCancelled
        })
        struct Payload: Encodable { let confirmed: Bool; let class_name: String; let request_id: String }
        let id = UUID().uuidString.lowercased()
        let data = try await classeraChannelData("/api/classera/sms/force-all", method: "POST", body: JSONEncoder().encode(Payload(confirmed: true, class_name: className, request_id: id)))
        let result = try JSONDecoder().decode(ClasseraSMSForceReceipt.self, from: data)
        guard result.request_id == id, result.class_name == className else { throw ClasseraDirectoryFailure.uncertain }
        return result
    }
    func classeraChannelStudent(_ phone: String) async throws -> ClasseraSMSStudent {
        guard ClasseraPhone.valid(phone) else { throw CancellationError() }
        let data: Data
        do { data = try await classeraChannelData("/api/classera/sms/subscribers/" + phone + "/channels") }
        catch let failure as HTTPFailure where [404,405,422].contains(failure.status) {
            return try await classeraSMSStudent(phone)
        }
        let value = try JSONDecoder().decode(ClasseraSMSStudent.self, from: data)
        guard value.phone == phone, value.subscriptions.allSatisfy({ $0.channels?.valid == true }) else { throw ClasseraDirectoryFailure.uncertain }
        return value
    }
    func setClasseraChannel(_ phone: String, change: ClasseraChannelChange) async throws -> ClasseraSMSStudent {
        guard ClasseraPhone.valid(phone), change.valid, canControl, !actionBusy else { throw CancellationError() }
        let context = latestReportsContext, epoch = studentsAccessGeneration, endpoint = activeBaseURL
        // Authorisation presents Face ID/confirmation and owns the action lock while
        // it is on screen. Taking actionBusy before entering it makes canControl
        // false during the hand-off and leaves the channel row spinning forever.
        try await authorizeConfirmed("Switch this class report’s delivery channel. Class membership stays unchanged.")
        // Channel preference changes are authenticated Orbit operations; they do
        // not require the separate JARVIS phone session to be foreground.
        guard accessAllowed, context == latestReportsContext, epoch == studentsAccessGeneration, endpoint == activeBaseURL else { throw CancellationError() }
        // The confirmation callback can briefly overlap another read/action
        // state update. The local channel row already serializes this mutation;
        // rejecting here silently drops the POST and leaves users believing the
        // move was attempted. Keep the request idempotent and let the server's
        // revision check reject a genuinely stale change.
        actionBusy = true; defer { actionBusy = false }
        let data = try await classeraChannelData("/api/classera/sms/subscribers/" + phone + "/channels", method: "POST", body: JSONEncoder().encode(change))
        let value = try JSONDecoder().decode(ClasseraSMSStudent.self, from: data)
        guard value.phone == phone, let saved = value.subscriptions.first(where: { $0.class_name == change.class_name }), saved.channels?.valid == true, saved.channels?.selected == change.channel else { throw ClasseraDirectoryFailure.uncertain }
        guard change.channel == .sms ? (saved.sms.opted_in && saved.sms.verified_at != nil) : !saved.sms.opted_in else { throw ClasseraDirectoryFailure.uncertain }
        return value
    }
    func classeraSMSStudent(_ phone: String) async throws -> ClasseraSMSStudent {
        guard ClasseraPhone.valid(phone) else { throw CancellationError() }
        let data = try await classeraChannelData("/api/classera/sms/subscribers/" + phone)
        let value = try JSONDecoder().decode(ClasseraSMSStudent.self, from: data)
        guard value.phone == phone else { throw ClasseraDirectoryFailure.uncertain }
        return value
    }
    func saveClasseraSMSPreference(_ phone: String, change: ClasseraSMSChange) async throws -> ClasseraSMSStudent {
        guard ClasseraPhone.valid(phone), change.valid, canControl, !actionBusy, !Task.isCancelled else { throw CancellationError() }
        let epoch = studentsAccessGeneration, context = latestReportsContext
        actionBusy = true; defer { actionBusy = false }
        try await authorizeConfirmed("Save this recipient’s explicitly reviewed SMS preference. No SMS is sent now.")
        do {
            try await DeviceAuthorization.waitForCallForeground(isForeground: phonePilotIsForeground, mayContinue: {
                self.accessAllowed && epoch == self.studentsAccessGeneration && context == self.latestReportsContext && !Task.isCancelled
            })
        } catch { throw CancellationError() }
        guard accessAllowed, epoch == studentsAccessGeneration, context == latestReportsContext, phonePilotIsForeground(), !Task.isCancelled else { throw CancellationError() }
        _ = try await classeraDirectoryData(path: "/api/classera/sms/subscribers/" + phone + "/preferences", method: "POST", body: JSONEncoder().encode(change))
        let result = try await classeraSMSStudent(phone)
        guard let saved = result.subscriptions.first(where: { $0.class_name == change.class_name }), saved.sms.opted_in == change.opted_in else { throw ClasseraDirectoryFailure.uncertain }
        return result
    }
    func loadClasseraStudent(phone: String) async throws -> ClasseraStudent {
        guard ClasseraPhone.valid(phone) else { throw APIError.message("Use 8–15 international digits, without + or spaces.") }
        let data = try await classeraDirectoryData(path: "/api/classera-students/\(phone)")
        guard let result = try? JSONDecoder().decode(ClasseraStudent.self, from: data), result.phone == phone, result.revision.count == 64 else {
            throw APIError.message("The Classera student response is incompatible.")
        }
        return result
    }
    func manageClasseraStudent(student: ClasseraStudent, action: StudentManagementAction) async throws -> ClasseraStudent? {
        guard action != .remove || student.isOptedOut else { throw APIError.message("Only a fully opted-out Classera profile can be removed. Use Suspend for other students.") }
        guard ClasseraPhone.valid(student.phone), action.isValid(for: student.activityStatus), accessAllowed, !actionBusy, !Task.isCancelled else { throw CancellationError() }
        actionBusy = true; actionProgress = "Updating Classera student…"
        defer { actionBusy = false; actionProgress = "" }
        let epoch = studentsAccessGeneration
        try await authorizeConfirmed("\(action.title) for this Classera student. This affects replies and daily reports.")
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        let payload = ClasseraManagementPayload(expectedRevision: student.revision, activityStatus: action.activityStatus?.rawValue)
        let path = "/api/classera-students/\(student.phone)" + (action == .remove ? "" : "/activity")
        let data = try await classeraDirectoryData(path: path, method: action == .remove ? "DELETE" : "PUT", body: JSONEncoder().encode(payload))
        let result: ClasseraStudent?
        if action == .remove {
            guard (try? JSONDecoder().decode(StudentMutationAcknowledgement.self, from: data))?.ok == true else { throw ClasseraDirectoryFailure.uncertain }
            result = nil
        } else {
            guard let record = try? JSONDecoder().decode(ClasseraStudent.self, from: data), record.phone == student.phone, record.activityStatus == action.activityStatus else { throw ClasseraDirectoryFailure.uncertain }
            result = record
        }
        invalidateClasseraDirectorySnapshot()
        servicesGeneration += 1; servicesRefresh?.cancel(); servicesRefresh = nil; servicesLoading = false
        classeraRecipients.removeAll(); await loadServices()
        return result
    }

    func setClasseraSubscriptionOverride(student: ClasseraStudent, allowMultiple: Bool) async throws -> ClasseraStudent {
        guard ClasseraPhone.valid(student.phone), student.subscriptionPolicy?.isValid == true,
              student.subscriptionPolicy?.enforced == true, accessAllowed, !actionBusy, !Task.isCancelled else { throw CancellationError() }
        actionBusy = true; actionProgress = "Updating class limit…"
        defer { actionBusy = false; actionProgress = "" }
        let epoch = studentsAccessGeneration
        try await authorizeConfirmed(allowMultiple ? "Allow this Classera student more than one class." : "Restore the one-class limit. Existing subscriptions will be preserved.")
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        let body = try JSONSerialization.data(withJSONObject: ["expected_revision": student.revision, "allow_multiple": allowMultiple])
        let data = try await classeraDirectoryData(path: "/api/classera-students/\(student.phone)/subscription-policy", method: "PUT", body: body)
        guard let result = try? JSONDecoder().decode(ClasseraStudent.self, from: data), result.phone == student.phone,
              result.subscriptionPolicy?.isValid == true, result.subscriptionPolicy?.enforced == true,
              result.subscriptionPolicy?.allowMultiple == allowMultiple else { throw ClasseraDirectoryFailure.uncertain }
        invalidateClasseraDirectorySnapshot()
        return result
    }
    func saveClasseraStudent(phone: String, payload: ClasseraStudentEdit) async throws -> ClasseraStudent {
        guard ClasseraPhone.valid(phone), accessAllowed, !actionBusy, !Task.isCancelled else { throw CancellationError() }
        actionBusy = true; actionProgress = "Saving Classera subscriptions…"
        defer { actionBusy = false; actionProgress = "" }
        let epoch = studentsAccessGeneration
        try await authorize("Update this student's Classera subscriptions. No message is sent now.")
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        let data = try await classeraDirectoryData(path: "/api/classera-students/\(phone)", method: "PUT", body: JSONEncoder().encode(payload))
        guard let result = try? JSONDecoder().decode(ClasseraStudent.self, from: data), result.phone == phone, result.revision.count == 64 else {
            throw ClasseraDirectoryFailure.uncertain
        }
        servicesGeneration += 1; servicesRefresh?.cancel(); servicesRefresh = nil; servicesLoading = false
        classeraRecipients.removeAll()
        invalidateClasseraDirectorySnapshot()
        await loadServices()
        return result
    }

    func createClasseraProfile(phone: String, name: String) async throws -> ClasseraStudent {
        guard ClasseraPhone.valid(phone), accessAllowed, !actionBusy else { throw CancellationError() }
        actionBusy = true; defer { actionBusy = false }
        let epoch = studentsAccessGeneration
        try await authorize("Add this Classera student profile. No message will be sent.")
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        let data = try await classeraDirectoryData(path: "/api/classera-students", method: "POST",
            body: JSONEncoder().encode(ClasseraCreatePayload(phone: phone, name: name)))
        guard let result = try? JSONDecoder().decode(ClasseraStudent.self, from: data),
              result.phone == phone, result.revision.count == 64 else { throw ClasseraDirectoryFailure.uncertain }
        invalidateClasseraDirectorySnapshot()
        return result
    }
    func renameClasseraStudent(student: ClasseraStudent, name: String) async throws -> ClasseraStudent {
        guard accessAllowed, !actionBusy else { throw CancellationError() }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw APIError.message("Enter a name of 1–120 characters.")
        }
        actionBusy = true; defer { actionBusy = false }
        let epoch = studentsAccessGeneration
        try await authorize("Save this student's Classera name. No message will be sent.")
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        let data = try await classeraDirectoryData(path: "/api/classera-students/\(student.phone)/name", method: "PUT",
            body: JSONEncoder().encode(ClasseraProfilePayload(name: trimmed, expectedRevision: student.revision)))
        guard let result = try? JSONDecoder().decode(ClasseraStudent.self, from: data),
              result.phone == student.phone, result.revision.count == 64 else { throw ClasseraDirectoryFailure.uncertain }
        invalidateClasseraDirectorySnapshot()
        return result
    }
    func loadClasseraMessaging(phone: String) async throws -> ClasseraMessagingResponse {
        guard ClasseraPhone.valid(phone) else { throw APIError.message("Invalid phone number.") }
        let data = try await classeraDirectoryData(path: "/api/classera-students/\(phone)/messaging")
        let result = try JSONDecoder().decode(ClasseraMessagingResponse.self, from: data)
        guard result.version == 1 && result.phone == phone else { throw APIError.message("Messaging response is incompatible.") }
        return result
    }
    func classeraTextStatus(phone: String, id: String) async throws -> ClasseraTextOperation {
        guard ClasseraPhone.valid(phone), UUID(uuidString: id) != nil else { throw APIError.message("Invalid saved operation.") }
        let data = try await classeraDirectoryData(path: "/api/classera-students/\(phone)/messaging/\(id)")
        return try JSONDecoder().decode(ClasseraTextOperation.self, from: data)
    }
    func sendClasseraText(phone: String, payload: ClasseraTextPayload, persist: () throws -> Void) async throws -> ClasseraTextOperation {
        guard ClasseraPhone.valid(phone), ["12F", "12E"].contains(payload.className),
              UUID(uuidString: payload.requestID) != nil,
              !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, payload.text.count <= 4096,
              accessAllowed, !actionBusy, !Task.isCancelled else { throw CancellationError() }
        actionBusy = true; defer { actionBusy = false }
        let epoch = studentsAccessGeneration
        try await authorizeConfirmed("Send this confirmed plain-text WhatsApp message to ONE person.")
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        try persist()
        let data = try await classeraDirectoryData(path: "/api/classera-students/\(phone)/messaging", method: "POST",
            body: JSONEncoder().encode(payload))
        let result = try JSONDecoder().decode(ClasseraTextOperation.self, from: data)
        guard result.id == payload.requestID && result.phone == phone else { throw ClasseraDirectoryFailure.uncertain }
        return result
    }

    static func isRefreshCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let underlying = error as NSError
        return underlying.domain == NSURLErrorDomain && underlying.code == NSURLErrorCancelled
    }

    func healthCheck() async throws -> HealthResponse {
        let (data, response) = try await get(path: "/api/health", authenticated: false)
        try validate(response)
        return try JSONDecoder().decode(HealthResponse.self, from: data)
    }

    // Reuse the app's URLSession, HTTPS validation and redirect protection.
    // Students uses its own Keychain connection and never sends the bearer token.
    // Mobile routes use only the Students credential and the same redirect-refusing
    // URLSession. Each invocation performs exactly one request, including mutations.
    func mobileData(connection: StudentsConnection, path: String, method: String = "GET", body: Data? = nil,
                    requestID: UUID? = nil) async throws -> Data {
        let connection = try connection.validated()
        guard accessAllowed && !previewMode && !Task.isCancelled else { throw CancellationError() }
        let epoch = studentsAccessGeneration
        var command = try request(path: path, method: method, authenticated: false, endpoint: connection.baseURL)
        command.setValue(connection.apiKey, forHTTPHeaderField: "X-API-Key")
        if let body { command.httpBody = body; command.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let requestID { command.setValue(requestID.uuidString, forHTTPHeaderField: "Idempotency-Key") }
        let (data, response) = try await session.data(for: command)
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        try validate(response)
        return data
    }

    private func authorizeConfirmed(_ reason: String) async throws {
        try await DeviceAuthorization.$confirmationProvided.withValue(true) {
            try await authorize(reason)
        }
    }

    func authorizeMobileSend(reason: String = "Send this confirmed plain-text message to one student.", progress: String = "Authorize one plain-text message…") async throws {
        guard accessAllowed && !actionBusy && !previewMode else { throw StudentMutationFailure.notSent }
        let epoch = studentsAccessGeneration
        actionBusy = true
        actionProgress = progress
        defer { actionBusy = false; actionProgress = "" }
        try await authorizeConfirmed(reason)
        guard accessAllowed && epoch == studentsAccessGeneration else { throw StudentMutationFailure.notSent }
    }

    func fetchFeedback(connection: StudentsConnection) async throws -> [FeedbackRecord] {
        let data = try await mobileData(connection: connection, path: "/api/feedback?unresolved=false")
        return try FeedbackRecord.decode(data)
    }
    func resolveFeedback(connection: StudentsConnection, id: Int, resolved: Bool) async throws {
        guard id > 0 else { throw APIError.message("Invalid feedback identifier.") }
        let epoch = studentsAccessGeneration
        try await authorizeMobileSend(reason: resolved ? "Mark this school feedback report resolved." : "Reopen this school feedback report.")
        guard epoch == studentsAccessGeneration && accessAllowed else { throw CancellationError() }
        actionBusy = true
        defer { actionBusy = false }
        let data = try await mobileData(connection: connection, path: "/api/feedback/\(id)", method: "PUT", body: JSONEncoder().encode(["resolved": resolved]))
        guard try JSONDecoder().decode(StudentMutationAcknowledgement.self, from: data).ok else { throw APIError.message("Feedback update was not acknowledged. Refresh before another action.") }
    }

    func invalidateStudentsConnection() { studentsAccessGeneration += 1 }

    func fetchSubjectCatalog(connection: StudentsConnection) async throws -> SubjectCatalog {
        do {
            let data = try await mobileData(connection: connection, path: "/api/subjects/catalog")
            return try JSONDecoder().decode(SubjectCatalog.self, from: data).validated()
        } catch let http as HTTPFailure where http.status == 404 { throw SubjectEditorError.catalogUnavailable }
    }

    func fetchStudentSubjects(connection: StudentsConnection, phone: String) async throws -> StudentSubjectSelection {
        guard MobileRules.validPhone(phone) else { throw SubjectEditorError.incompatibleSelection }
        let data = try await mobileData(connection: connection, path: "/api/students/\(phone)/subjects")
        return try JSONDecoder().decode(StudentSubjectSelection.self, from: data)
    }

    func saveStudentSubjects(connection: StudentsConnection, phone: String, payload: SubjectSavePayload) async throws -> StudentSubjectSelection {
        guard MobileRules.validPhone(phone), payload.expectedRevision.count == 64,
              Set(payload.optionalSubjects).count == payload.optionalSubjects.count,
              Set(payload.optionalSubjects).isSubset(of: SubjectCatalog.optionalIDs),
              payload.removeLegacySubjectIDs.isEmpty || payload.removeLegacySubjectIDs == ["computer_science"] else {
            throw SubjectEditorError.incompatibleSelection
        }
        let epoch = studentsAccessGeneration
        do { try await authorizeMobileSend(reason: "Save this student's optional subjects. This does not send a WhatsApp message.", progress: "Authorize subject changes…") }
        catch {
            if DeviceAuthorization.isCancellation(error) || Self.isRefreshCancellation(error) { throw StudentMutationFailure.notSent }
            throw StudentMutationFailure.authorizationFailed
        }
        guard epoch == studentsAccessGeneration && accessAllowed && !Task.isCancelled else { throw StudentMutationFailure.notSent }
        actionBusy = true
        actionProgress = "Saving optional subjects…"
        defer { actionBusy = false; actionProgress = "" }
        // Exactly one PUT. Recovery is performed only with authenticated GET.
        let data = try await mobileData(connection: connection, path: "/api/students/\(phone)/subjects", method: "PUT", body: JSONEncoder().encode(payload))
        return try JSONDecoder().decode(StudentSubjectSelection.self, from: data)
    }

    func fetchStudents(connection: StudentsConnection) async throws -> StudentsSnapshot {
        let connection = try connection.validated()
        guard accessAllowed && !Task.isCancelled && !previewMode else { throw CancellationError() }
        var command = try request(path: "/api/students", authenticated: false, endpoint: connection.baseURL)
        command.setValue(connection.apiKey, forHTTPHeaderField: "X-API-Key")
        command.timeoutInterval = 10
        let epoch = studentsAccessGeneration
        let (data, response) = try await session.data(for: command)
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        try validate(response)
        let receivedAt = Date()
        let students = try JSONDecoder().decode([Student].self, from: data)
        guard Set(students.map(\.phone)).count == students.count else {
            throw APIError.message("The Students response contains duplicate phone numbers.")
        }
        return StudentsSnapshot(students: students, receivedAt: receivedAt)
    }

    func mutateStudent(connection: StudentsConnection, phone: String, action: StudentManagementAction) async throws {
        let connection = try connection.validated()
        guard !phone.isEmpty, phone.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw APIError.message("The student identifier is invalid. Refresh the Students list.")
        }
        guard accessAllowed && !previewMode && !actionBusy && !Task.isCancelled else { throw StudentMutationFailure.notSent }
        actionBusy = true
        actionProgress = "Authorize student management…"
        defer { actionBusy = false; actionProgress = "" }
        let epoch = studentsAccessGeneration
        do {
            try await authorizeConfirmed("\(action.title) in the Students directory. \(action.explanation)")
        } catch {
            if DeviceAuthorization.isCancellation(error) || Self.isRefreshCancellation(error) { throw StudentMutationFailure.notSent }
            throw StudentMutationFailure.authorizationFailed
        }
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw StudentMutationFailure.notSent }
        let path = "/api/students/\(phone)" + (action == .remove ? "" : "/activity")
        var command = try request(path: path, method: action == .remove ? "DELETE" : "PUT", authenticated: false, endpoint: connection.baseURL)
        command.setValue(connection.apiKey, forHTTPHeaderField: "X-API-Key")
        if let status = action.activityStatus {
            command.setValue("application/json", forHTTPHeaderField: "Content-Type")
            command.httpBody = try JSONEncoder().encode(StudentActivityPayload(activityStatus: status.rawValue))
        }
        actionProgress = "Updating student…"
        // Exactly one mutation request. Never use GET failover or retry it.
        do {
            let (data, response) = try await session.data(for: command)
            guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw StudentMutationFailure.uncertain }
            try validate(response)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let acknowledgement = try? JSONDecoder().decode(StudentMutationAcknowledgement.self, from: data),
                  acknowledgement.ok else { throw StudentMutationFailure.uncertain }
        } catch let failure as HTTPFailure {
            throw failure
        } catch {
            throw StudentMutationFailure.uncertain
        }
    }

    static func encodedContainerName(_ name: String) throws -> String {
        guard !name.isEmpty, let encoded = name.addingPercentEncoding(withAllowedCharacters:
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) else {
            throw APIError.message("The container name is invalid.")
        }
        return encoded
    }

    func processAction(id: Int, name: String, action: ServerAction) async {
        guard dashboard?.processes.contains(where: { $0.id == id }) == true else { actionError = "Process is not in the verified snapshot."; return }
        await performAction(path: "/api/process/\(id)/\(action.rawValue)", name: name, action: action)
    }

    func dockerAction(name: String, action: ServerAction) async {
        guard dashboard?.containers.contains(where: { $0.name == name }) == true else { actionError = "Container is not in the verified snapshot."; return }
        do {
            let encoded = try Self.encodedContainerName(name)
            await performAction(path: "/api/docker/\(encoded)/\(action.rawValue)", name: name, action: action)
        } catch { actionError = friendly(error) }
    }

    private func performAction(path: String, name: String, action: ServerAction,
                               authorizationReason: String? = nil, refreshServices: Bool = false, activityTitle: String? = nil,
                               body: Data? = nil) async {
        guard !actionBusy else { return }
        guard !previewMode else { actionError = "Preview mode cannot send server commands."; return }
        guard canControl else { actionError = "Refresh the dashboard and reconnect before sending a command."; return }
        actionBusy = true
        actionProgress = "Authorize \(activityTitle ?? action.title)…"
        actionNotice = nil
        defer { actionBusy = false; actionProgress = "" }
        let eventTitle = activityTitle ?? "\(action.title) \(name)"
        var eventResult = ActivityEvent.Result.uncertain
        defer { library.record(title: eventTitle, result: eventResult) }
        var commandStarted = false
        let generation = refreshGeneration
        do {
            try await authorizeConfirmed(authorizationReason ?? "\(action.title) \(name) on your server.")
            guard accessAllowed && generation == refreshGeneration else { throw CancellationError() }
            var command = try request(path: path, method: "POST")
            if let body {
                command.httpBody = body
                command.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            actionProgress = "Sending request for \(name)…"
            commandStarted = true
            let (data, response) = try await session.data(for: command)
            guard accessAllowed && generation == refreshGeneration else { return }
            try validate(response)
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["ok"] as? Bool == false || object["success"] as? Bool == false {
                throw APIError.message("The server declined the command.")
            }
            actionNotice = refreshServices ? "Request accepted for \(name). Check its last result below." : "\(action.title) requested for \(name)."
            eventResult = .accepted
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            clearNoticeSoon()
            if refreshServices { await loadServices() } else { await loadDashboard() }
        } catch {
            guard accessAllowed && generation == refreshGeneration else {
                if !commandStarted { eventResult = .cancelled }
                return
            }
            eventResult = commandStarted && error is URLError ? .uncertain : .failed
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            if DeviceAuthorization.isCancellation(error) {
                eventResult = .cancelled
                actionNotice = "Cancelled. No command was sent."
                clearNoticeSoon()
            } else if !commandStarted && Self.isRefreshCancellation(error) {
                eventResult = .cancelled
                actionNotice = "Cancelled. No command was sent."
                clearNoticeSoon()
            } else if commandStarted && error is URLError {
                actionError = "The connection was interrupted. The command may have reached the server. Refresh to check before trying again."
                if Self.isRefreshCancellation(error) {
                    needsVerification = true
                } else {
                    connection = .unreachable
                    errorMessage = "Refresh to verify the server state."
                }
            } else {
                actionError = friendly(error)
                if let http = error as? HTTPFailure, [401, 403].contains(http.status) {
                    connection = .unauthorized
                    errorMessage = actionError
                }
            }
        }
    }

    private func clearNoticeSoon() {
        noticeTask?.cancel()
        noticeTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self.actionNotice = nil
        }
    }

    func uploadWhatsAppAttachment(_ attachment: OrbitWhatsAppMediaDraft) async throws -> OrbitWhatsAppAttachment {
        guard accessAllowed, !previewMode, !Task.isCancelled else { throw CancellationError() }
        let context = latestReportsContext
        var query = URLComponents()
        query.queryItems = [URLQueryItem(name: "kind", value: attachment.kind.rawValue), URLQueryItem(name: "mime", value: attachment.mime)]
        var command = try request(path: "/api/jarvis/whatsapp/media/" + attachment.id + "?" + (query.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B"), method: "PUT")
        command.timeoutInterval = 90
        command.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        command.setValue(Data(attachment.name.utf8).base64EncodedString(), forHTTPHeaderField: "X-Orbit-File-Name")
        if let thumbnail = attachment.thumbnail { command.setValue(thumbnail, forHTTPHeaderField: "X-Orbit-Thumbnail") }
        command.setValue(String(attachment.size), forHTTPHeaderField: "Content-Length")
        let (data, response) = try await session.upload(for: command, fromFile: attachment.url)
        guard accessAllowed, latestReportsContext == context, !Task.isCancelled else { throw CancellationError() }
        try validate(response)
        let result = try JSONDecoder().decode(OrbitWhatsAppAttachment.self, from: data)
        guard result.id == attachment.id, result.kind == attachment.kind, result.size == attachment.size else { throw URLError(.badServerResponse) }
        return result
    }

    func downloadWhatsAppAttachment(_ attachment: OrbitWhatsAppAttachment) async throws -> URL {
        guard accessAllowed, !previewMode, !Task.isCancelled, UUID(uuidString: attachment.id) != nil else { throw CancellationError() }
        let context = latestReportsContext
        var command = try request(path: "/api/jarvis/whatsapp/media/" + attachment.id)
        command.timeoutInterval = 90
        let (temporary, response) = try await session.download(for: command)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard accessAllowed, latestReportsContext == context, !Task.isCancelled else { throw CancellationError() }
        try validate(response)
        return try OrbitWhatsAppMediaDraft.copy(temporary, name: attachment.name, kind: attachment.kind, mime: attachment.mime).url
    }

    func jarvisNativeRequest<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 22) async throws -> T {
        guard accessAllowed, !previewMode, !Task.isCancelled else { throw CancellationError() }
        let context = latestReportsContext
        var command = try request(path: path)
        command.httpMethod = method
        command.timeoutInterval = timeout
        if let body { command.httpBody = body; command.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: command)
        guard accessAllowed, latestReportsContext == context, !Task.isCancelled else { throw CancellationError() }
        try validate(response)
        guard data.count <= 2_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else { throw HTTPFailure(status: http.statusCode) }
    }

    func friendly(_ error: Error) -> String {
        if let http = error as? HTTPFailure {
            switch http.status {
            case 401, 403: return "Authentication failed. Check your server token in Settings."
            case 300...399: return "The server redirected this request. Check the HTTPS URL in Settings."
            default: return "The server returned HTTP \(http.status). Try refreshing shortly."
            }
        }
        if Self.isRefreshCancellation(error) { return "Refresh cancelled. Your last snapshot is available." }
        if error is DecodingError { return "The server response could not be read. Your last snapshot is still available." }
        if let url = error as? URLError {
            if url.code == .timedOut { return "The server took too long to respond. Pull down to retry." }
            return "Cannot reach the server. Check your internet connection and try again."
        }
        return error.localizedDescription
    }
}

extension ServerAPI {
    func latestClasseraReports() async throws -> LatestClasseraReportsResponse {
        guard accessAllowed && !previewMode && !Task.isCancelled else { throw CancellationError() }
        guard !tokenProvider().isEmpty else { throw LatestClasseraReportsFailure.authenticationRequired }
        let context = latestReportsContext
        let accessEpoch = studentsAccessGeneration
        // Reuse Orbit's Keychain-backed request builder and no-redirect session.
        let command = try request(path: "/api/classera/latest-reports", endpoint: baseURL)
        let (data, response) = try await session.data(for: command)
        guard accessAllowed && context == latestReportsContext && accessEpoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw LatestClasseraReportsFailure.invalidResponse }
        if [401, 403].contains(http.statusCode) { throw LatestClasseraReportsFailure.authenticationRequired }
        guard [200, 503].contains(http.statusCode) else {
            if [404, 501].contains(http.statusCode) { throw LatestClasseraReportsFailure.endpointUnavailable }
            throw HTTPFailure(status: http.statusCode)
        }
        guard data.count <= 65_536,
              let result = try? JSONDecoder().decode(LatestClasseraReportsResponse.self, from: data),
              result.isValid else { throw LatestClasseraReportsFailure.invalidResponse }
        if http.statusCode == 503 && (result.status != "unavailable" || result.observedCount != 0) {
            throw LatestClasseraReportsFailure.invalidResponse
        }
        return result
    }
}

struct HTTPFailure: Error {
    let status: Int
    let detail: String?
    init(status: Int, detail: String? = nil) {
        self.status = status
        self.detail = detail
    }
}
enum APIError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}






// The JARVIS screen uses this factory after live verification; owner credentials remain native-only.
extension ServerAPI {
    func makeVerifiedJarvisBroker() throws -> JarvisAppSessionBroker {
        guard JarvisAppSessionRollout.enabled else { throw JarvisBootstrapError.notVerified }
        let originalURL = try Self.validatedBaseURL(baseURL)
        guard originalURL.absoluteString == "https://control.admin-ai.site" || originalURL.absoluteString == "https://control.admin-ai.site/" else {
            throw JarvisBootstrapError.invalidResponse
        }
        guard accessAllowed else { throw JarvisBootstrapError.locked }
        let originalToken = tokenProvider()
        guard !originalToken.isEmpty else { throw JarvisBootstrapError.locked }
        return JarvisAppSessionBroker(requestBuilder: { [weak self] path, body in
            guard let self, self.accessAllowed else { throw JarvisBootstrapError.locked }
            var command = try self.request(path: path, method: "POST", endpoint: originalURL.absoluteString)
            command.httpBody = body
            return command
        }, isAllowed: { [weak self] in
            guard let self else { return false }
            return self.accessAllowed && self.baseURL == originalURL.absoluteString && self.tokenProvider() == originalToken
        })
    }
}




extension ServerAPI {
    func classeraExamBreak() async throws -> ClasseraExamBreakState {
        try await classeraExamBreakRequest()
    }

    func setClasseraExamBreak(_ change: ClasseraExamBreakChange) async throws -> ClasseraExamBreakState {
        guard canControl && !previewMode && !Task.isCancelled else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        let endpoint = activeBaseURL
        actionBusy = true
        actionProgress = change.title
        defer { actionBusy = false; actionProgress = "" }
        try await authorizeConfirmed(change.title)
        guard accessAllowed && !needsVerification && connection == .connected,
              context == latestReportsContext && epoch == studentsAccessGeneration,
              endpoint == activeBaseURL && !Task.isCancelled else { throw CancellationError() }
        return try await classeraExamBreakRequest(change)
    }

    private func classeraExamBreakRequest(_ change: ClasseraExamBreakChange? = nil) async throws -> ClasseraExamBreakState {
        guard accessAllowed && !previewMode && !Task.isCancelled else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        let path = "/api/services/classera/exam-break" + (change?.pathSuffix ?? "")
        let command = try request(path: path, method: change == nil ? "GET" : "POST")
        let (data, response) = try await session.data(for: command)
        guard accessAllowed && context == latestReportsContext && epoch == studentsAccessGeneration && !Task.isCancelled else {
            throw CancellationError()
        }
        guard response.url == command.url else { throw URLError(.badServerResponse) }
        try validate(response)
        let state = try JSONDecoder().decode(ClasseraExamBreakState.self, from: data)
        guard state.classes["12F"] != nil, state.classes["12E"] != nil else {
            throw URLError(.cannotParseResponse)
        }
        return state
    }

    func classeraActionsHistory() async throws -> ClasseraActionsHistory {
        try await classeraMonitoringRequest("/api/classera/report-settings/history")
    }

    private func classeraMonitoringRequest<T: ClasseraVersioned>(_ path: String,
        query: [String: String] = [:], method: String = "GET", body: Data? = nil) async throws -> T {
        guard accessAllowed && !previewMode && !Task.isCancelled else { throw CancellationError() }
        let epoch = studentsAccessGeneration
        var parts = URLComponents()
        parts.queryItems = query.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let suffix = parts.percentEncodedQuery.map { "?" + $0.replacingOccurrences(of: "+", with: "%2B") } ?? ""
        var command = try request(path: path + suffix, method: method, endpoint: baseURL)
        if let body { command.httpBody = body; command.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: command) }
        catch {
            if method != "GET" { throw ClasseraMonitoringFailure.uncertain }
            throw error
        }
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else {
            if method != "GET" { throw ClasseraMonitoringFailure.uncertain }
            throw CancellationError()
        }
        guard let http = response as? HTTPURLResponse else { throw ClasseraMonitoringFailure.invalidResponse }
        guard [200, 202].contains(http.statusCode) else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String ?? ""
            throw ClasseraMonitoringFailure.http(http.statusCode, code == "sending_disabled" ? code : "")
        }
        guard let result = try? JSONDecoder().decode(T.self, from: data), result.version == 1 else {
            throw method == "GET" ? ClasseraMonitoringFailure.invalidResponse : ClasseraMonitoringFailure.uncertain
        }
        return result
    }
    private func reportSettingsPath(_ classID: String) throws -> String {
        guard ["classera-1", "classera-2"].contains(classID) else { throw ClasseraMonitoringFailure.invalidResponse }
        return "/api/classera/report-settings/" + classID
    }
    func classeraReportSettings(_ classID: String) async throws -> ClasseraReportSettings {
        let value: ClasseraReportSettings = try await classeraMonitoringRequest(reportSettingsPath(classID))
        guard value.isValid && value.class_id == classID else { throw ClasseraMonitoringFailure.invalidResponse }
        return value
    }
    func classeraBulkAIPreview(_ classID: String, value: Int) async throws -> ClasseraAIPreview {
        guard [0, 1].contains(value) else { throw ClasseraMonitoringFailure.invalidResponse }
        let result: ClasseraAIPreview = try await classeraMonitoringRequest(reportSettingsPath(classID) + "/bulk-ai/preview",
            method: "POST", body: JSONEncoder().encode(["ai_enabled": value]))
        guard result.isValid && result.class_id == classID && result.ai_enabled == value else { throw ClasseraMonitoringFailure.invalidResponse }
        return result
    }
    func classeraReportOperation(_ classID: String, requestID: String) async throws -> ClasseraReportOperation {
        guard UUID(uuidString: requestID)?.uuidString.lowercased() == requestID else { throw ClasseraMonitoringFailure.invalidResponse }
        let value: ClasseraReportOperation = try await classeraMonitoringRequest(reportSettingsPath(classID) + "/operations/" + requestID)
        guard value.isValid && value.class_id == classID && value.request_id == requestID else { throw ClasseraMonitoringFailure.invalidResponse }
        return value
    }
    private func reportMutation(_ classID: String, suffix: String, method: String, body: Data,
        requestID: String, reason: String, beforeSubmit: () throws -> Void) async throws -> ClasseraReportOperation {
        let path = try reportSettingsPath(classID) + suffix
        guard accessAllowed && !previewMode && !actionBusy && !Task.isCancelled,
              UUID(uuidString: requestID)?.uuidString.lowercased() == requestID else { throw ClasseraMonitoringFailure.notSent }
        let epoch = studentsAccessGeneration
        actionBusy = true; actionProgress = "Authorize report settings…"
        defer { actionBusy = false; actionProgress = "" }
        do { try await authorizeConfirmed(reason) } catch { throw ClasseraMonitoringFailure.notSent }
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw ClasseraMonitoringFailure.notSent }
        try beforeSubmit()
        let result: ClasseraReportOperation = try await classeraMonitoringRequest(path, method: method, body: body)
        guard result.isValid && result.class_id == classID && result.request_id == requestID else { throw ClasseraMonitoringFailure.uncertain }
        classeraRecipients.removeAll()
        return result
    }
    func applyClasseraBulkAI(_ classID: String, payload: ClasseraBulkAIPayload,
        beforeSubmit: () throws -> Void) async throws -> ClasseraReportOperation {
        guard [0, 1].contains(payload.ai_enabled), payload.expected_affected_count >= 0 else { throw ClasseraMonitoringFailure.notSent }
        let result = try await reportMutation(classID, suffix: "/bulk-ai/operations", method: "POST", body: JSONEncoder().encode(payload),
            requestID: payload.request_id, reason: "Change \(payload.expected_affected_count) eligible subscriptions in the selected class to \(payload.ai_enabled == 1 ? "AI" : "No AI"). No message is sent now.", beforeSubmit: beforeSubmit)
        guard result.kind == "bulk-ai" && result.status == "completed" && result.affected_count == payload.expected_affected_count else { throw ClasseraMonitoringFailure.uncertain }
        return result
    }
    func saveClasseraReportNotice(_ classID: String, payload: ClasseraNoticePayload,
        beforeSubmit: () throws -> Void) async throws -> ClasseraReportOperation {
        guard payload.text.count <= 1000 else { throw ClasseraMonitoringFailure.notSent }
        let result = try await reportMutation(classID, suffix: "/next-notice", method: "PUT", body: JSONEncoder().encode(payload),
            requestID: payload.request_id, reason: "Save the notice for only the next class-wide report. This does not send a message now.", beforeSubmit: beforeSubmit)
        guard result.kind == "next-notice" && result.status == "completed" && result.affected_count == 0 else { throw ClasseraMonitoringFailure.uncertain }
        return result
    }
    func cancelClasseraReportOperation(_ classID: String, requestID: String) async throws -> ClasseraReportOperation {
        try await reportMutation(classID, suffix: "/operations/" + requestID + "/cancel", method: "POST", body: Data("{}".utf8),
            requestID: requestID, reason: "Cancel an unresolved report request if it has not applied. Completed changes are not undone.", beforeSubmit: {})
    }
    func classeraWaitingList() async throws -> ClasseraWaitingResponse {
        try await classeraMonitoringRequest("/api/classera/waiting-list")
    }
    func classeraReadyPreview(_ classID: String) async throws -> ClasseraReadyPreview {
        let result: ClasseraReadyPreview = try await classeraMonitoringRequest("/api/classera/class-ready/preview", query: ["class_id": classID])
        guard result.class_id == classID, result.eligible_count >= 0,
              result.eligible_count == result.students.filter(\.eligible).count else { throw ClasseraMonitoringFailure.invalidResponse }
        return result
    }
    func classeraDeliveryHistory(_ query: [String: String]) async throws -> ClasseraHistoryResponse {
        try await classeraMonitoringRequest("/api/classera/delivery-history", query: query)
    }
    func classeraDailyStatistics(_ query: [String: String]) async throws -> ClasseraStatisticsResponse {
        let result: ClasseraStatisticsResponse = try await classeraMonitoringRequest("/api/classera/daily-statistics", query: query)
        guard Self.validClasseraCounts(result.counts, total: result.attempts),
              result.reports.allSatisfy({ Self.validClasseraCounts($0.counts, total: $0.attempts) &&
                  ($0.expected == nil || $0.expected! >= 0) &&
                  ($0.delivery_rate == nil || (0...100).contains($0.delivery_rate!)) }),
              result.delivery_rate == nil || (0...100).contains(result.delivery_rate!) else {
            throw ClasseraMonitoringFailure.invalidResponse
        }
        return result
    }
    func aiKeyUsage(days: Int, className: String) async throws -> AIKeyUsageResponse {
        guard [1, 7, 30].contains(days), ["All", "12F", "12E"].contains(className) else {
            throw ClasseraMonitoringFailure.invalidResponse
        }
        let result: AIKeyUsageResponse = try await classeraMonitoringRequest("/api/classera/ai-key-usage",
            query: ["days": String(days), "class_name": className])
        guard result.isValid, result.days == days, result.class_name == className else {
            throw ClasseraMonitoringFailure.invalidResponse
        }
        return result
    }
    private static func validClasseraCounts(_ counts: [String: Int], total: Int) -> Bool {
        total >= 0 && Set(counts.keys) == Set(ClasseraDeliveryState.all) &&
            counts.values.allSatisfy { $0 >= 0 } && counts.values.reduce(0,+) == total
    }
    func classeraReadyOperation(_ identifier: String) async throws -> ClasseraReadyOperation {
        guard let uuid = UUID(uuidString: identifier), uuid.uuidString.lowercased() == identifier else {
            throw ClasseraMonitoringFailure.invalidResponse
        }
        let result: ClasseraReadyOperation = try await classeraMonitoringRequest("/api/classera/class-ready/operations/" + identifier)
        guard result.request_id == identifier, result.total >= 0,
              result.total == result.recipients.count,
              Self.validClasseraCounts(result.counts, total: result.total) else { throw ClasseraMonitoringFailure.invalidResponse }
        return result
    }
    func sendClasseraReady(_ payload: ClasseraReadyPayload, beforeSubmit: () throws -> Void) async throws -> ClasseraReadyOperation {
        guard accessAllowed && !previewMode && !actionBusy && !Task.isCancelled else { throw ClasseraMonitoringFailure.notSent }
        actionBusy = true; actionProgress = "Authorize class notification…"
        defer { actionBusy = false; actionProgress = "" }
        let epoch = studentsAccessGeneration
        do { try await authorizeConfirmed("Invite \(payload.expected_eligible_count) waiting students in \(payload.class_id) to opt in. This sends WhatsApp notifications.") }
        catch { throw ClasseraMonitoringFailure.notSent }
        guard accessAllowed && epoch == studentsAccessGeneration && !Task.isCancelled else { throw ClasseraMonitoringFailure.notSent }
        try beforeSubmit() // Persist identity before the only POST. Failure aborts the send.
        let result: ClasseraReadyOperation = try await classeraMonitoringRequest("/api/classera/class-ready/operations",
            method: "POST", body: JSONEncoder().encode(payload))
        guard result.request_id == payload.request_id, result.class_id == payload.class_id,
              result.total == payload.expected_eligible_count else { throw ClasseraMonitoringFailure.uncertain }
        return result
    }
}

@MainActor
extension ServerAPI {
    func downloads(folder: String? = nil, cursor: String? = nil) async throws -> OrbitDownloadsResponse {
        if let folder, !OrbitDownloadItem.validID(folder) { throw OrbitDownloadsError.invalid }
        if let cursor, cursor.isEmpty || cursor.count > 6 || !cursor.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) { throw OrbitDownloadsError.invalid }
        var query: [String] = []
        if let folder { query.append("folder=" + folder) }
        if let cursor { query.append("cursor=" + cursor) }
        let path = "/api/downloads" + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
        let data = try await downloadsData(path: path, limit: 2_097_152, file: false)
        guard let result = try? JSONDecoder().decode(OrbitDownloadsResponse.self, from: data), result.valid else {
            throw OrbitDownloadsError.invalid
        }
        return result
    }
    func downloadFile(id: String) async throws -> Data {
        guard OrbitDownloadItem.validID(id) else { throw OrbitDownloadsError.invalid }
        return try await downloadsData(path: "/api/downloads/files/" + id, limit: 25 * 1024 * 1024, file: true)
    }
    private func downloadsData(path: String, limit: Int, file: Bool) async throws -> Data {
        guard accessAllowed && !previewMode && !Task.isCancelled else { throw CancellationError() }
        guard !tokenProvider().isEmpty else { throw OrbitDownloadsError.authentication }
        let context = latestReportsContext
        let accessEpoch = studentsAccessGeneration
        var command = try request(path: path, endpoint: baseURL)
        command.timeoutInterval = file ? 30 : 10
        command.setValue(file ? "application/octet-stream" : "application/json", forHTTPHeaderField: "Accept")
        // The existing native session rejects redirects. Never give a preview URL
        // or permanent authorization header to a web view.
        let (bytes, response) = try await session.bytes(for: command)
        guard accessAllowed && context == latestReportsContext && accessEpoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse, response.url == command.url else { throw OrbitDownloadsError.invalid }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw OrbitDownloadsError.authentication
        case 404: throw file ? OrbitDownloadsError.notFound : OrbitDownloadsError.unavailable
        case 501, 503: throw OrbitDownloadsError.unavailable
        case 413: throw OrbitDownloadsError.tooLarge
        default: throw OrbitDownloadsError.invalid
        }
        guard response.expectedContentLength <= Int64(limit) else { throw OrbitDownloadsError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            if data.count % 4096 == 0 {
                guard accessAllowed && context == latestReportsContext && accessEpoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
            }
            guard data.count < limit else { throw OrbitDownloadsError.tooLarge }
            data.append(byte)
        }
        guard accessAllowed && context == latestReportsContext && accessEpoch == studentsAccessGeneration && !Task.isCancelled else { throw CancellationError() }
        return data
    }
}



// Append this extension to ServerAPI.swift so it reuses the existing private session.
extension ServerAPI {
    var phonePilotStatusIsFresh: Bool {
        guard let refreshed = phonePilotRefreshed else { return false }
        return Date().timeIntervalSince(refreshed) < 20 && phonePilotContext == latestReportsContext
            && phonePilotEpoch == studentsAccessGeneration && phonePilotBase == activeBaseURL
    }
    func invalidatePhonePilotStatus() { phonePilotGeneration += 1; phonePilotRefreshed = nil }
    private func phonePilotRequest<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil,
                                                  contentType: String = "application/json") async throws -> T {
        guard accessAllowed && !previewMode && !Task.isCancelled else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        let originalBase = activeBaseURL
        var command = try request(path: path, method: method, endpoint: originalBase)
        command.timeoutInterval = 25
        command.setValue(contentType, forHTTPHeaderField: "Content-Type")
        command.httpBody = body
        let (data, response) = try await session.data(for: command)
        guard accessAllowed && context == latestReportsContext && epoch == studentsAccessGeneration && originalBase == activeBaseURL && !Task.isCancelled else { throw CancellationError() }
        guard let response = response as? HTTPURLResponse, response.url == command.url,
              data.count < 32768 else { throw URLError(.badServerResponse) }
        guard response.statusCode == 200 else { throw HTTPFailure(status: response.statusCode) }
        return try JSONDecoder().decode(T.self, from: data)
    }
    func phonePilotStatus() async throws -> OrbitPhonePilotStatus {
        phonePilotGeneration += 1
        let generation = phonePilotGeneration
        var verified = false
        defer { if !verified && generation == phonePilotGeneration { phonePilotRefreshed = nil } }
        let result: OrbitPhonePilotStatus = try await phonePilotRequest("/api/jarvis-phone/status")
        guard generation == phonePilotGeneration else { throw CancellationError() }
        guard result.version == 1 else { throw URLError(.cannotParseResponse) }
        phonePilotRefreshed = Date()
        phonePilotContext = latestReportsContext
        phonePilotEpoch = studentsAccessGeneration
        phonePilotBase = activeBaseURL
        verified = true
        return result
    }
    func phonePilotSend(_ command: OrbitPhonePilotCommand) async throws -> OrbitPhonePilotResult {
        guard canControl && !previewMode && !Task.isCancelled,
              command.isValid, phonePilotStatusIsFresh, phonePilotIsForeground() else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        let endpoint = activeBaseURL
        actionBusy = true
        actionProgress = "Authorize phone controls…"
        defer { actionBusy = false; actionProgress = "" }
        try await authorizeConfirmed(command.confirmationMessage)
        guard accessAllowed && !needsVerification && connection == .connected,
              phonePilotIsForeground(),
              context == latestReportsContext && epoch == studentsAccessGeneration,
              endpoint == activeBaseURL && phonePilotStatusIsFresh && !Task.isCancelled else { throw CancellationError() }
        // Consume freshness before the only POST, including uncertain outcomes.
        phonePilotRefreshed = nil
        let result: OrbitPhonePilotResult = try await phonePilotRequest("/api/jarvis-phone/commands", method: "POST", body: JSONEncoder().encode(command))
        guard result.request_id == command.request_id, ["applied", "pending_phone", "failed", "unknown", "queued", "accepted"].contains(result.status) else { throw URLError(.cannotParseResponse) }
        return result
    }
    func diaaCallHistory(number: String, start: Date, end: Date, offset: Int) async throws -> OrbitDiaaCallHistory {
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "number", value: number),
            URLQueryItem(name: "start", value: String(Int(start.timeIntervalSince1970))),
            URLQueryItem(name: "end", value: String(Int(end.timeIntervalSince1970))),
            URLQueryItem(name: "offset", value: String(offset))
        ]
        guard let encoded = query.percentEncodedQuery else { throw URLError(.badURL) }
        return try await phonePilotRequest("/api/jarvis-phone/diaa-history?" + encoded.replacingOccurrences(of: "+", with: "%2B"))
    }

    func diaaSettings() async throws -> OrbitDiaaSettings {
        try await phonePilotRequest("/api/jarvis-phone/diaa-settings")
    }

    func diaaAudio(_ clip: String) async throws -> Data {
        guard accessAllowed && !previewMode && !Task.isCancelled,
              clip.range(of: "^[a-z0-9-]{1,50}$", options: .regularExpression) != nil else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        let endpoint = activeBaseURL
        let command = try request(path: "/api/jarvis-phone/diaa-audio/" + clip, method: "GET", endpoint: endpoint)
        let (data, response) = try await session.data(for: command)
        guard accessAllowed && context == latestReportsContext && epoch == studentsAccessGeneration,
              endpoint == activeBaseURL && !Task.isCancelled,
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == command.url, http.mimeType == "audio/wav",
              data.count <= 2_160_044 else { throw URLError(.badServerResponse) }
        return data
    }

    func uploadDiaaAudio(_ files: [URL]) async throws -> OrbitDiaaUploadSummary {
        guard (1...20).contains(files.count) else { throw APIError.message("Select up to 20 audio files at a time.") }
        return try await withDiaaWriteAuthorization("Upload \(files.count) Diaa audio file(s)") { canSubmit in
            var summary = OrbitDiaaUploadSummary()
            for url in files {
                guard canSubmit() else { break }
                let data: Data
                do {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let file = try FileHandle(forReadingFrom: url)
                    defer { try? file.close() }
                    data = try file.read(upToCount: 8 * 1024 * 1024 + 1) ?? Data()
                } catch {
                    summary.rejected += 1
                    continue
                }
                var query = URLComponents()
                query.queryItems = [URLQueryItem(name: "filename", value: url.lastPathComponent)]
                guard !data.isEmpty, data.count <= 8 * 1024 * 1024, let encoded = query.percentEncodedQuery else {
                    summary.rejected += 1
                    continue
                }
                guard canSubmit() else { break }
                do {
                    let next: OrbitDiaaSettings = try await phonePilotRequest(
                        "/api/jarvis-phone/diaa-audio?" + encoded.replacingOccurrences(of: "+", with: "%2B"),
                        method: "POST", body: data, contentType: "application/octet-stream")
                    summary.settings = next
                    summary.uploaded += 1
                } catch let error as HTTPFailure where [413, 422].contains(error.status) {
                    summary.rejected += 1
                } catch {
                    summary.unconfirmed = true
                    break
                }
            }
            return summary
        }
    }

    func editDiaaAudio(_ clip: String, title: String? = nil) async throws -> OrbitDiaaSettings {
        guard clip != "noqta", clip.range(of: "^[a-z0-9-]{1,50}$", options: .regularExpression) != nil else {
            throw URLError(.badURL)
        }
        let body = try title.map { try JSONEncoder().encode(["title": $0]) }
        return try await writeDiaaSettings("/api/jarvis-phone/diaa-audio/" + clip,
                                           reason: title == nil ? "Delete Diaa audio" : "Rename Diaa audio",
                                           body: body, method: title == nil ? "DELETE" : "PUT")
    }

    func callDiaaNumber(_ input: String) async throws {
        guard let destination = DiaaCallNumber.normalized(input) else { throw URLError(.badURL) }
        let id = UUID().uuidString.lowercased()
        let body = try JSONEncoder().encode(["request_id": id, "destination": destination])
        let result: OrbitPhonePilotResult = try await writeDiaaSettings(
            "/api/jarvis-phone/diaa-call", reason: "Call \(destination) from Orbit", body: body,
            method: "POST", faceIDRequired: true)
        guard result.request_id == id, result.status == "queued" else { throw URLError(.cannotParseResponse) }
    }

    func saveDiaaSettings(_ update: OrbitDiaaPlaylistUpdate) async throws -> OrbitDiaaSettings {
        try await writeDiaaSettings("/api/jarvis-phone/diaa-settings", reason: "Save Diaa playlist",
                                    body: JSONEncoder().encode(update))
    }

    func setDiaaEnabled(_ enabled: Bool) async throws {
        let result: OrbitDiaaPauseState = try await writeDiaaSettings(
            "/api/jarvis-phone/diaa-state", reason: enabled ? "Enable Diaa" : "Disable Diaa for everyone",
            body: JSONEncoder().encode(["paused": !enabled]))
        guard result.paused == !enabled else { throw URLError(.badServerResponse) }
    }

    private func writeDiaaSettings<T: Decodable>(_ path: String, reason: String, body: Data?,
                                                 method: String = "PUT", contentType: String = "application/json",
                                                 faceIDRequired: Bool = false) async throws -> T {
        try await withDiaaWriteAuthorization(reason, faceIDRequired: faceIDRequired) { _ in
            try await phonePilotRequest(path, method: method, body: body, contentType: contentType)
        }
    }

    private func withDiaaWriteAuthorization<T>(_ reason: String, faceIDRequired: Bool = false,
                                                operation: (() -> Bool) async throws -> T) async throws -> T {
        guard canControl && (faceIDRequired || phonePilotIsForeground()) && !Task.isCancelled else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        let endpoint = activeBaseURL
        actionBusy = true
        defer { actionBusy = false }
        func maySubmit() -> Bool {
            accessAllowed && !needsVerification && connection == .connected &&
                context == latestReportsContext && epoch == studentsAccessGeneration &&
                endpoint == activeBaseURL && !Task.isCancelled
        }
        if faceIDRequired {
            func mayContinueCall() -> Bool {
                maySubmit() && UIApplication.shared.applicationState != .background
            }
            // The confirmation sheet and the system Face ID sheet each affect foreground state.
            try await Task.sleep(for: .milliseconds(300))
            try await DeviceAuthorization.waitForCallForeground(
                isForeground: phonePilotIsForeground, mayContinue: mayContinueCall)
            try await DeviceAuthorization.authorizeFaceID(reason: reason)
            try await DeviceAuthorization.waitForCallForeground(
                isForeground: phonePilotIsForeground, mayContinue: mayContinueCall)
        } else {
            try await authorizeConfirmed(reason)
        }
        guard maySubmit() && phonePilotIsForeground() else { throw CancellationError() }
        return try await operation { maySubmit() && phonePilotIsForeground() }
    }

    func phonePilotQueue() async throws -> OrbitPhoneQueue {
        try await phonePilotRequest("/api/jarvis-phone/queue")
    }
    func phonePairingQR() async throws -> OrbitPhonePairing {
        guard canControl && !previewMode && phonePilotIsForeground() else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        actionBusy = true
        defer { actionBusy = false }
        try await authorize("Display the private Android companion pairing QR.")
        guard accessAllowed && phonePilotIsForeground() && context == latestReportsContext && epoch == studentsAccessGeneration && !Task.isCancelled else {
            throw CancellationError()
        }
        let pairing: OrbitPhonePairing = try await phonePilotRequest("/api/jarvis-phone/pairing-qr", method: "POST")
        guard phonePilotIsForeground() else { throw CancellationError() }
        guard pairing.format == "orbit-phone-pairing", pairing.version == 1,
              pairing.key.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              UUID(uuidString: pairing.device) != nil else { throw URLError(.cannotParseResponse) }
        return pairing
    }
}

extension ServerAPI {
    func internetTracker(phone input: String) async throws -> InternetTrackerSnapshot {
        guard let phone = InternetTrackerFormat.phone(input) else { throw APIError.message("Invalid contact number.") }
        let result: InternetTrackerSnapshot = try await jarvisNativeRequest("/api/jarvis/internet/" + phone)
        guard result.phone == phone, result.version == 1 else { throw URLError(.cannotParseResponse) }
        return result
    }
    func internetContacts() async throws -> InternetTrackerDirectory {
        let result: InternetTrackerDirectory = try await jarvisNativeRequest("/api/jarvis/internet/contacts")
        guard result.version == 1 else { throw URLError(.cannotParseResponse) }
        return result
    }
    func updateInternetTracker(phone input: String, change: InternetTrackerChange) async throws -> InternetTrackerSnapshot {
        guard !previewMode, let phone = InternetTrackerFormat.phone(input), change.valid else { throw CancellationError() }
        return try await withDiaaWriteAuthorization(change.mayStartCheck ? "Authorize this Internet check and its selected delivery channel" : "Save Internet Tracker settings", faceIDRequired: change.mayStartCheck) { maySubmit in
            guard maySubmit() else { throw CancellationError() }
            let result: InternetTrackerSnapshot = try await self.jarvisNativeRequest("/api/jarvis/internet/" + phone, method: "POST", body: JSONEncoder().encode(change))
            guard result.phone == phone, result.version == 1 else { throw URLError(.cannotParseResponse) }
            if change.action == "name" { self.internetDirectoryRevision += 1 }
            return result
        }
    }
    func vnStat() async throws -> VnStatSnapshot { try await jarvisNativeRequest("/api/vnstat") }
    func internetRecording(phone input: String, event: String) async throws -> URL {
        guard let phone = InternetTrackerFormat.phone(input), event.range(of: #"^[A-F0-9]{8}$"#, options: .regularExpression) != nil,
              accessAllowed, !previewMode, !Task.isCancelled else { throw CancellationError() }
        let context = latestReportsContext
        var command = try request(path: "/api/jarvis/internet/" + phone + "/recordings/" + event)
        command.timeoutInterval = 45
        let (temporary, response) = try await session.download(for: command)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard accessAllowed, context == latestReportsContext, !Task.isCancelled else { throw CancellationError() }
        if (response as? HTTPURLResponse)?.statusCode == 410 { throw APIError.message("Recording expired") }
        try validate(response)
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size >= 44, size <= 50*1024*1024 else { throw APIError.message("Recording unavailable") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-internet-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let privateFolder = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = privateFolder.appendingPathComponent(event + ".wav")
        do {
            try FileManager.default.copyItem(at: temporary, to: file)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600], ofItemAtPath: file.path)
            return file
        } catch { InternetRecordingFiles.remove(file); throw error }
    }
    func changeIncomingOverride(_ change: OrbitIncomingOverrideChange) async throws -> OrbitAllowedCallers {
        guard canControl, !previewMode, phonePilotIsForeground(), !Task.isCancelled, change.isValid else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        let endpoint = activeBaseURL
        actionBusy = true
        defer { actionBusy = false }
        try await authorizeConfirmed(change.action == "override" ? "Force incoming mode, including unknown callers, for the selected duration" : "Stop the incoming mode override for new calls")
        try await DeviceAuthorization.waitForCallForeground(isForeground: phonePilotIsForeground, mayContinue: {
            self.accessAllowed && context == self.latestReportsContext && epoch == self.studentsAccessGeneration && endpoint == self.activeBaseURL && !Task.isCancelled
        })
        guard accessAllowed, !needsVerification, connection == .connected, phonePilotIsForeground(),
              context == latestReportsContext, epoch == studentsAccessGeneration, endpoint == activeBaseURL, !Task.isCancelled else { throw CancellationError() }
        return try await jarvisNativeRequest("/api/jarvis/allowed-callers", method: "POST", body: JSONEncoder().encode(change))
    }
    func allowedCallers() async throws -> OrbitAllowedCallers {
        try await jarvisNativeRequest("/api/jarvis/allowed-callers")
    }
    func changeAllowedCaller(_ change: OrbitCallerChange) async throws -> OrbitAllowedCallers {
        guard canControl, !previewMode, phonePilotIsForeground(), !Task.isCancelled,
              ["save", "delete"].contains(change.action), OrbitCallerNumber.normalized(change.number) == change.number else { throw CancellationError() }
        let context = latestReportsContext
        let epoch = studentsAccessGeneration
        let endpoint = activeBaseURL
        actionBusy = true
        defer { actionBusy = false }
        try await authorizeConfirmed(change.action == "delete" ? "Remove this allowed caller" : "Save this caller's incoming modes")
        try await DeviceAuthorization.waitForCallForeground(isForeground: phonePilotIsForeground, mayContinue: {
            self.accessAllowed && context == self.latestReportsContext && epoch == self.studentsAccessGeneration && endpoint == self.activeBaseURL && !Task.isCancelled
        })
        guard accessAllowed, !needsVerification, connection == .connected, phonePilotIsForeground(),
              context == latestReportsContext, epoch == studentsAccessGeneration, endpoint == activeBaseURL, !Task.isCancelled else { throw CancellationError() }
        return try await jarvisNativeRequest("/api/jarvis/allowed-callers", method: "POST", body: JSONEncoder().encode(change))
    }
}
