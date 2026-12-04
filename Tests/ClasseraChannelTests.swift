import XCTest
import SwiftUI
import UIKit
@testable import Orbit

@MainActor final class ClasseraChannelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    override func setUp() async throws {
        suite = "ClasseraChannelTests.\(UUID())"; defaults = UserDefaults(suiteName: suite)
        MockURLProtocol.requests = []; MockURLProtocol.onStart = nil
    }
    override func tearDown() async throws {
        MockURLProtocol.handler = nil; MockURLProtocol.onStart = nil
        defaults.removePersistentDomain(forName: suite)
    }
    private func api() -> ServerAPI {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        return ServerAPI(session: URLSession(configuration: config), defaults: defaults,
                         tokenProvider: { "channel-test-owner" }, authorize: { _ in }, phonePilotIsForeground: { true })
    }
    private func object(_ selected: String = "whatsapp", legacy: Bool = false, reviewed: Bool = false) -> [String: Any] {
        var sub: [String: Any] = ["class_name":"12F", "name":"Sample student", "status":"active", "ai_enabled":true,
            "can_opt_in":true, "sms":["opted_in":reviewed,"revision":"sms-revision","verified_at":reviewed ? 1_800_000_000 as Any : NSNull(),"evidence":NSNull()]]
        if !legacy {
            sub["channels"] = ["selected":selected,"revision":String(repeating:"b",count:64),
                "whatsapp_enabled":selected == "whatsapp","sms_enabled":selected == "sms", "sms_ready":false,
                "sms_blocks":reviewed ? ["production_disabled"] : ["production_disabled","sms_authorization_missing","number_unverified"]]
        }
        return ["phone":"201000000001","name":"Sample student","activity_status":"allowed",
                "identity_revision":String(repeating:"a",count:64),"subscriptions":[sub],"consent_history":[],"delivery_history":[],"events":[]]
    }
    private func data(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject:value) }
    private func student(_ selected: String = "whatsapp") throws -> ClasseraSMSStudent {
        try JSONDecoder().decode(ClasseraSMSStudent.self,from:data(object(selected)))
    }
    private func connected() async throws -> ServerAPI {
        MockURLProtocol.handler = { _ in (200,try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        let value = api(); await value.loadDashboard(); XCTAssertTrue(value.canControl); MockURLProtocol.requests = []; return value
    }
    func testSelectionIsOneEnumAndSMSRequiresExplicitReviewPayload() throws {
        let s = try student()
        for mode in ClasseraReportChannel.allCases {
            let change = ClasseraChannelChange(student:s,subscription:s.subscriptions[0],channel:mode)
            XCTAssertTrue(change.valid)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(change)) as? [String:Any])
            XCTAssertEqual(Set(body.keys),["request_id","class_name","channel","expected_revision","expected_identity_revision","sms_confirmed"])
            XCTAssertEqual(body["sms_confirmed"] as? Bool,mode == .sms)
            XCTAssertEqual(body["channel"] as? String,mode.rawValue)
            XCTAssertEqual(body["request_id"] as? String,change.request_id)
        }
        XCTAssertNil(ClasseraReportChannel(rawValue:"both"))
    }
    func testInconsistentServerFlagsAreRejectedAndAllSMSBlocksAreVisible() throws {
        let s = try student("sms"); let state = try XCTUnwrap(s.subscriptions[0].channels)
        XCTAssertTrue(state.valid); XCTAssertFalse(state.sms_ready)
        XCTAssertTrue(state.smsStatus!.contains("authorization")); XCTAssertTrue(state.smsStatus!.contains("unverified"))
        let invalid = ClasseraChannelState(selected:.sms,revision:String(repeating:"b",count:64),whatsapp_enabled:true,sms_enabled:true,sms_ready:false,sms_blocks:[])
        XCTAssertFalse(invalid.valid)
        var legacy = object(); var subscriptions = try XCTUnwrap(legacy["subscriptions"] as? [[String:Any]])
        subscriptions[0].removeValue(forKey:"ai_enabled"); subscriptions[0]["status"] = "opted_out"; legacy["subscriptions"] = subscriptions
        let unknown = try JSONDecoder().decode(ClasseraSMSStudent.self,from:data(legacy)).subscriptions[0]
        XCTAssertEqual(unknown.aiLabel,"Unavailable"); XCTAssertEqual(unknown.statusLabel,"Opted out")
    }
    func testSwitchUsesExactlyOneAuthenticatedAtomicRequest() async throws {
        let api = try await connected(); let s = try student(); let returned = try data(object("sms",reviewed:true))
        let change = ClasseraChannelChange(student:s,subscription:s.subscriptions[0],channel:.sms)
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod,"POST"); XCTAssertEqual(request.url!.path,"/api/classera/sms/subscribers/201000000001/channels")
            XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer channel-test-owner")
            return (200,returned)
        }
        let result = try await api.setClasseraChannel(s.phone,change:change)
        XCTAssertEqual(result.subscriptions[0].channels?.selected,.sms)
        XCTAssertEqual(MockURLProtocol.requests.count,1)
    }
    func testUnknownWriteIsNotRetried() async throws {
        let api = try await connected(); let s = try student()
        MockURLProtocol.handler = { _ in throw URLError(.timedOut) }
        do { _ = try await api.setClasseraChannel(s.phone,change:.init(student:s,subscription:s.subscriptions[0],channel:.sms)); XCTFail("Expected uncertain result") }
        catch { XCTAssertEqual(error as? ClasseraDirectoryFailure,.uncertain) }
        XCTAssertEqual(MockURLProtocol.requests.count,1)
    }
    func testStaleWriteIsNotRetried() async throws {
        let api = try await connected(); let s = try student()
        MockURLProtocol.handler = { _ in (409,Data()) }
        do { _ = try await api.setClasseraChannel(s.phone,change:.init(student:s,subscription:s.subscriptions[0],channel:.sms)); XCTFail("Expected conflict") }
        catch { XCTAssertEqual(error as? ClasseraDirectoryFailure,.conflict) }
        XCTAssertEqual(MockURLProtocol.requests.count,1)
    }
    func testIncompleteAtomicReplyIsNotReportedAsSuccessOrRetried() async throws {
        let api = try await connected(); let s = try student(); let incomplete = try data(object("sms"))
        MockURLProtocol.handler = { _ in (200,incomplete) }
        do { _ = try await api.setClasseraChannel(s.phone,change:.init(student:s,subscription:s.subscriptions[0],channel:.sms)); XCTFail("Expected uncertain state") }
        catch { XCTAssertEqual(error as? ClasseraDirectoryFailure,.uncertain) }
        XCTAssertEqual(MockURLProtocol.requests.count,1)
    }
    func testLegacyServerRemainsReadableWithoutInventingChannelState() async throws {
        let response = try data(["version":1,"production_approved":false,"classes":[["id":"12F","class_name":"12F"]],"students":[object(legacy:true)]])
        MockURLProtocol.handler = { request in request.url!.path.hasSuffix("/channels") ? (404,Data()) : (200,response) }
        let value = try await api().classeraChannelDirectory()
        XCTAssertNil(value.exclusive_channels); XCTAssertNil(value.students.first?.subscriptions.first?.channels)
        XCTAssertTrue(MockURLProtocol.requests.allSatisfy { $0.httpMethod == "GET" })
    }
    func testLegacyShapeOnNewPathRemainsReadable() async throws {
        let response = try data(["version":1,"production_approved":false,"classes":[["id":"12F","class_name":"12F"]],"students":[object(legacy:true)]])
        MockURLProtocol.handler = { request in
            XCTAssertTrue(request.url!.path.hasSuffix("/channels")); return (200,response)
        }
        let value = try await api().classeraChannelDirectory()
        XCTAssertNil(value.exclusive_channels); XCTAssertNil(value.students.first?.subscriptions.first?.channels)
    }
    func testNativeTabsAndExclusiveSwitchLayoutsNeverWrite() async throws {
        var sms = object("sms",reviewed:true); sms["phone"] = "201000000002"; sms["name"] = "SMS sample student"
        let detail = try data(object()); let smsDetail = try data(sms)
        let list = try data(["version":1,"production_approved":false,"exclusive_channels":true,
            "classes":[["id":"12F","class_name":"12F"]],"students":[object(),sms]])
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod,"GET")
            return (200,request.url!.path == "/api/classera/sms/subscribers/channels" ? list : request.url!.path.contains("201000000002") ? smsDetail : detail)
        }
        let api = api()
        try await capture("classera-whatsapp-tab",content:ClasseraSubscriberWorkspace(api:api))
        try await capture("classera-sms-tab",content:ClasseraSubscriberWorkspace(api:api,initialChannel:.sms))
        try await capture("classera-exclusive-channels",content:ClasseraSubscriberProfile(api:api,phone:"201000000001"))
        try await capture("classera-sms-profile",content:ClasseraSubscriberProfile(api:api,phone:"201000000002"))
        try await capture("classera-channel-large-type",content:ClasseraSubscriberProfile(api:api,phone:"201000000001").environment(\.dynamicTypeSize,.accessibility3))
        XCTAssertTrue(MockURLProtocol.requests.allSatisfy { $0.httpMethod == "GET" })
    }
    func testBriefAppSwitchKeepsTheDirectoryWithoutAnotherRead() async throws {
        let list = try data(["version":1,"production_approved":false,"exclusive_channels":true,
            "classes":[["id":"12F","class_name":"12F"]],"students":[object()]])
        MockURLProtocol.handler = { request in XCTAssertEqual(request.httpMethod,"GET");return (200,list) }
        let phase = ChannelPhaseFixture(); let api = api()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene:scene);window.frame=CGRect(x:0,y:0,width:390,height:844)
        let loaded = expectation(description: "Verified channel snapshot loaded")
        window.rootViewController=UIHostingController(rootView:ChannelPhaseHost(api:api,phase:phase,onSnapshotLoaded:{ loaded.fulfill() }))
        window.makeKeyAndVisible();defer{window.isHidden=true;window.rootViewController=nil}
        await fulfillment(of:[loaded],timeout:15)
        XCTAssertEqual(MockURLProtocol.requests.count,1)
        phase.value = .background;await settle();phase.value = .active;await settle()
        XCTAssertEqual(MockURLProtocol.requests.count,1)
    }
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(400))
    }
    private func capture<V:View>(_ name: String,content:V) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene:scene); window.frame = CGRect(x:0,y:0,width:390,height:844)
        window.rootViewController = UIHostingController(rootView:NavigationStack { content }.preferredColorScheme(.dark).environment(\.scenePhase,.active))
        window.makeKeyAndVisible(); defer { window.isHidden = true; window.rootViewController = nil }
        try? await Task.sleep(for: .milliseconds(1000)); window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds:window.bounds).image { _ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:true) }
        let attachment = XCTAttachment(image:image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}

@MainActor private final class ChannelPhaseFixture: ObservableObject { @Published var value = ScenePhase.active }
@MainActor private struct ChannelPhaseHost: View {
    let api: ServerAPI
    @ObservedObject var phase: ChannelPhaseFixture
    let onSnapshotLoaded: () -> Void
    var body: some View { NavigationStack { ClasseraSubscriberWorkspace(api:api,onSnapshotLoaded:onSnapshotLoaded) }.environment(\.scenePhase,phase.value) }
}
