import XCTest
@testable import Orbit

@MainActor final class ChannelSettingsTests: XCTestCase {
    override func tearDown() async throws {
        MockURLProtocol.handler = nil; MockURLProtocol.onStart = nil; MockURLProtocol.requests = []
    }
    private func api(_ defaults: UserDefaults, authorize: @escaping (String) async throws -> Void = { _ in }) -> ServerAPI {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        return ServerAPI(session: URLSession(configuration: config), defaults: defaults,
            tokenProvider: { "sms-fixture" }, authorize: authorize, phonePilotIsForeground: { true })
    }
    func testPersonalSMSUsesOneBearerPostAndKeepsStableIDWithoutClassOrJarvisSession() async throws {
        let suite = "ChannelSettings.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let api = api(defaults)
        MockURLProtocol.handler = { _ in (200, try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        await api.loadDashboard(); MockURLProtocol.requests = []
        let id = UUID().uuidString.lowercased()
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST"); XCTAssertEqual(request.url?.path, "/api/jarvis-phone/sms")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sms-fixture")
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }; data.append(buffer, count: count)
                }
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["request_id", "phone", "text", "confirmed"])
            XCTAssertEqual(body["request_id"] as? String, id)
            return (200, try JSONSerialization.data(withJSONObject: ["id":id,"phone":"+201000000001","status":"queued","created_at":1790000000]))
        }
        let result = try await api.sendPersonalSMS(.init(request_id: id, phone: "+201000000001", text: "Fixture", confirmed: true))
        XCTAssertEqual(result.status, "queued"); XCTAssertEqual(MockURLProtocol.requests.count, 1)
    }
    func testPersonalSMSUnknownResponseIsNotRetried() async throws {
        let suite = "ChannelSettings.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let api = api(defaults)
        MockURLProtocol.handler = { _ in (200, try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        await api.loadDashboard(); MockURLProtocol.requests = []
        MockURLProtocol.handler = { _ in throw URLError(.timedOut) }
        do {
            _ = try await api.sendPersonalSMS(.init(request_id: UUID().uuidString.lowercased(), phone: "+201000000001", text: "Fixture", confirmed: true))
            XCTFail("Uncertain sends must not succeed")
        } catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertEqual(MockURLProtocol.requests.count, 1); XCTAssertFalse(api.actionBusy)
    }
    func testLockDuringSMSAuthorizationPreventsPost() async throws {
        let suite = "ChannelSettings.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var instance: ServerAPI!
        instance = api(defaults, authorize: { _ in instance.setAccessAllowed(false) })
        MockURLProtocol.handler = { _ in (200, try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        await instance.loadDashboard(); MockURLProtocol.requests = []
        do {
            _ = try await instance.sendPersonalSMS(.init(request_id: UUID().uuidString.lowercased(), phone: "+201000000001", text: "Fixture", confirmed: true)); XCTFail()
        } catch { }
        XCTAssertTrue(MockURLProtocol.requests.isEmpty)
    }
    func testWindowRequiresExplicitPermissionAndPositiveVerifiedTime() async throws {
        let suite = "ChannelSettings.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for (open, seconds, permitted, expected) in [(true,3600,true,true),(false,0,true,false),(true,3600,false,false),(false,300,true,false)] {
            let store = ClasseraWindowStore(fetch: { phone in
                .init(version: 1, phone: phone, whatsappWindows: [.init(className: "12F", windowOpen: open, secondsLeft: seconds, lastInboundAt: nil, canSendPlaintext: permitted)])
            })
            XCTAssertFalse(store.canSendPlaintext)
            await store.refresh(api: api(defaults), phone: "201000000001")
            XCTAssertEqual(store.canSendPlaintext, expected)
            store.clear(); XCTAssertFalse(store.canSendPlaintext)
        }
    }
    func testWiFiNameChangesNeverStartCheckAndRejectControls() {
        var change = InternetTrackerChange(action: "name", revision: String(repeating: "a", count: 64))
        change.name = "Saved contact"; XCTAssertTrue(change.valid); XCTAssertFalse(change.mayStartCheck)
        change.name = ""; XCTAssertTrue(change.valid)
        change.name = "Bad\nName"; XCTAssertFalse(change.valid)
        change.name = String(repeating: "a", count: 121); XCTAssertFalse(change.valid)
    }
}
