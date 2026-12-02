import Foundation
import Combine

@MainActor
final class LatestClasseraReportsStore: ObservableObject {
    @Published private(set) var snapshot: LatestClasseraReportsResponse?
    @Published private(set) var state: LatestClasseraReportsState = .idle
    private var generation = 0
    private var freshness = ReadSnapshotFreshness()
    private let clock: () -> Date
    private var receivedAt: Date?
    init(clock: @escaping () -> Date = Date.init) { self.clock = clock }
    static func holdsAutomaticRefresh(now: Date, receivedAt: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Africa/Cairo")!
        let hour = calendar.component(.hour, from: now)
        guard hour >= 16 || hour < 14 else { return false }
        var start = calendar.date(bySettingHour: 14, minute: 0, second: 0, of: now)!
        if hour < 14 { start = calendar.date(byAdding: .day, value: -1, to: start)! }
        return receivedAt >= start && receivedAt <= now
    }
    var loading: Bool { state == .loading }

    func clear(preserveSnapshot: Bool = false) {
        generation += 1
        if !preserveSnapshot { snapshot = nil; freshness.clear() }
        if snapshot == nil || state == .loading { state = .idle }
    }

    func loadIfNeeded(context: UUID, fetch: () async throws -> LatestClasseraReportsResponse) async {
        if snapshot != nil, freshness.belongs(to: context), let receivedAt,
           Self.holdsAutomaticRefresh(now: clock(), receivedAt: receivedAt) { return }
        if snapshot != nil, freshness.isFresh(context: context) { return }
        await load(context: context, fetch: fetch)
    }
    func load(context: UUID? = nil, fetch: () async throws -> LatestClasseraReportsResponse) async {
        guard !loading && !Task.isCancelled else { return }
        generation += 1
        let epoch = generation
        if let context {
            if !freshness.belongs(to: context) { snapshot = nil }
        } else {
            // Callers without an authenticated context cannot reuse a snapshot.
            snapshot = nil
        }
        state = .loading
        do {
            let value = try await fetch()
            guard epoch == generation && !Task.isCancelled else {
                if epoch == generation { state = .idle }
                return
            }
            guard value.isValid else { throw LatestClasseraReportsFailure.invalidResponse }
            snapshot = value
            receivedAt = clock()
            if let context { freshness.record(context: context) }
            switch value.observedCount {
            case 2: state = .ready
            case 1: state = .partial
            default: state = .unavailable
            }
        } catch {
            guard epoch == generation else { return }
            if error is CancellationError || Task.isCancelled ||
                (error as? URLError)?.code == .cancelled {
                state = .idle
            } else if let failure = error as? LatestClasseraReportsFailure {
                switch failure {
                case .authenticationRequired:
                    snapshot = nil; freshness.clear(); state = .authenticationRequired
                case .endpointUnavailable: state = .unavailable
                case .invalidResponse: state = .failed
                }
            } else {
                state = .failed
            }
        }
    }
}

