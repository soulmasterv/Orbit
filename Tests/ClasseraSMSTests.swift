import XCTest
import SwiftUI
import UIKit
@testable import Orbit

@MainActor final class ClasseraSMSTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    override func setUp() async throws {
        suite = "ClasseraSMSTests.\(UUID())"; defaults = UserDefaults(suiteName: suite)
        MockURLProtocol.requests = []; MockURLProtocol.onStart = nil
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite); MockURLProtocol.handler = nil; MockURLProtocol.onStart = nil
    }
    private func api(foreground: @escaping () -> Bool = { true }) -> ServerAPI {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        return ServerAPI(session: URLSession(configuration: config), defaults: defaults, tokenProvider: { "sms-owner-fixture" }, authorize: { _ in }, phonePilotIsForeground: foreground)
    }
    private func object(opted: Bool = false, verified: Bool = false) -> [String: Any] {
        ["phone":"201000000001","name":"SMS fixture student","activity_status":"allowed","identity_revision":"identity-fixture",
         "subscriptions":[["class_name":"12F","name":"SMS fixture student","status":"active","can_opt_in":true,
                           "sms":["opted_in":opted,"revision":"preference-fixture","verified_at":verified ? 1_800_000_000 as Any : NSNull(),"evidence":NSNull()]]],
         "consent_history":[],"delivery_history":[["id":"owner-test-fixture","class_id":"12F","created_at":1_800_000_000,"status":"delivered","test":1]],"events":[]]
    }
    private func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    private func student(opted: Bool = false, verified: Bool = false) throws -> ClasseraSMSStudent {
        try JSONDecoder().decode(ClasseraSMSStudent.self, from: data(object(opted: opted, verified: verified)))
    }
    func testOneConfirmationControlsOptInAndRetainsExistingVerification() throws {
        let fresh = try student(); let verified = try student(opted: true, verified: true)
        let first = ClasseraSMSChange(student: fresh, subscription: fresh.subscriptions[0], confirmed: true, evidence: "Recipient explicitly consented")
        XCTAssertEqual(first.verification, "verify"); XCTAssertTrue(first.opted_in)
        for confirmed in [true,false] {
            let change = ClasseraSMSChange(student: verified, subscription: verified.subscriptions[0], confirmed: confirmed, evidence: "Fresh recipient decision")
            XCTAssertEqual(change.verification, "keep"); XCTAssertEqual(change.opted_in, confirmed)
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["class_name","opted_in","verification","evidence","expected_revision","expected_identity_revision"])
        XCTAssertEqual(body["expected_revision"] as? String, "preference-fixture")
        XCTAssertEqual(body["expected_identity_revision"] as? String, "identity-fixture")
    }
    func testFreshEvidenceIsRequiredAndBounded() throws {
        let s = try student()
        for evidence in ["", " old ", String(repeating:"x", count:501)] {
            XCTAssertFalse(ClasseraSMSChange(student:s,subscription:s.subscriptions[0],confirmed:false,evidence:evidence).valid)
        }
        XCTAssertTrue(ClasseraSMSChange(student:s,subscription:s.subscriptions[0],confirmed:false,evidence:"Explicit opt out").valid)
    }
    func testReadsUseExistingOwnerAuthenticationAndNeverWrite() async throws {
        let detail = try data(object()); let list = try data(["version":1,"production_approved":false,"classes":[["id":"12F","class_name":"12F"]],"students":[object()]])
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod,"GET"); XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer sms-owner-fixture")
            XCTAssertNil(request.value(forHTTPHeaderField:"Origin")); XCTAssertNil(request.value(forHTTPHeaderField:"X-API-Key"))
            return (200,request.url!.path.hasSuffix("subscribers") ? list : detail)
        }
        let api = api(); let directory = try await api.classeraSMSDirectory(); let value = try await api.classeraSMSStudent("201000000001")
        XCTAssertFalse(directory.production_approved); XCTAssertEqual(value.delivery_history?.first?["status"]?.text,"delivered")
        XCTAssertEqual(MockURLProtocol.requests.count,2)
    }
    private func connectedAPI() async throws -> ServerAPI {
        MockURLProtocol.handler = { _ in (200, try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        let api = api(); await api.loadDashboard(); XCTAssertTrue(api.canControl); MockURLProtocol.requests = []; return api
    }
    func testSaveMakesOnePreferenceRequestThenReadsServerState() async throws {
        let api = try await connectedAPI(); let initial = try student(); let returned = try data(object(opted:true,verified:true)); var posts = 0
        MockURLProtocol.handler = { request in
            XCTAssertTrue(request.url!.path.hasPrefix("/api/classera/sms/subscribers/"))
            if request.httpMethod == "POST" { posts += 1; XCTAssertTrue(request.url!.path.hasSuffix("/preferences")) }
            return (200,returned)
        }
        let result = try await api.saveClasseraSMSPreference(initial.phone,change:.init(student:initial,subscription:initial.subscriptions[0],confirmed:true,evidence:"Recipient confirmed in person"))
        XCTAssertEqual(posts,1); XCTAssertTrue(result.subscriptions[0].sms.opted_in)
        XCTAssertEqual(MockURLProtocol.requests.map(\.httpMethod),["POST","GET"])
        XCTAssertFalse(MockURLProtocol.requests.contains { $0.url?.path == "/api/classera/sms/preferences" })
    }
    func testStaleEditsAreRejectedWithoutRetry() async throws {
        let api = try await connectedAPI(); let s = try student(); var calls = 0
        MockURLProtocol.handler = { _ in calls += 1; return (409,Data(#"{"error":"identity_changed"}"#.utf8)) }
        do { _ = try await api.saveClasseraSMSPreference(s.phone,change:.init(student:s,subscription:s.subscriptions[0],confirmed:false,evidence:"Recipient opted out today")); XCTFail("Expected conflict") }
        catch { XCTAssertEqual(error as? ClasseraDirectoryFailure,.conflict) }
        XCTAssertEqual(calls,1)
    }
    func testAmbiguousWriteIsNeverResent() async throws {
        let api = try await connectedAPI(); let s = try student(); var calls = 0
        MockURLProtocol.handler = { _ in calls += 1; throw URLError(.timedOut) }
        do { _ = try await api.saveClasseraSMSPreference(s.phone,change:.init(student:s,subscription:s.subscriptions[0],confirmed:false,evidence:"Recipient opted out today")); XCTFail("Expected uncertain result") }
        catch { XCTAssertEqual(error as? ClasseraDirectoryFailure,.uncertain) }
        XCTAssertEqual(calls,1)
    }
    func testBackgroundSafetyGuardRejectsWithoutAnyPreferenceRequest() async throws {
        MockURLProtocol.handler = { _ in (200, try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        let api = api(foreground: { false }); await api.loadDashboard(); MockURLProtocol.requests = []
        let s = try student()
        do { _ = try await api.saveClasseraSMSPreference(s.phone,change:.init(student:s,subscription:s.subscriptions[0],confirmed:false,evidence:"Recipient opted out today")); XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(MockURLProtocol.requests.isEmpty)
    }
    func testSaveWaitsForForegroundAfterAuthenticationWithoutRetrying() async throws {
        var checks = 0
        let api = api(foreground: { checks += 1; return checks >= 2 })
        MockURLProtocol.handler = { _ in (200, try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        await api.loadDashboard(); MockURLProtocol.requests = []
        let s = try student(); let result = try data(object(opted:true,verified:true))
        MockURLProtocol.handler = { _ in (200,result) }
        _ = try await api.saveClasseraSMSPreference(s.phone,change:.init(student:s,subscription:s.subscriptions[0],confirmed:true,evidence:"Recipient confirmed in person"))
        XCTAssertGreaterThanOrEqual(checks,2)
        XCTAssertEqual(MockURLProtocol.requests.map(\.httpMethod),["POST","GET"])
    }
    func testNativeSMSListAndSingleConfirmationLayoutsNeverSave() async throws {
        let detail = try data(object()); let list = try data(["version":1,"production_approved":false,"classes":[["id":"12F","class_name":"12F"]],"students":[object()]])
        MockURLProtocol.handler = { request in XCTAssertEqual(request.httpMethod,"GET"); return (200,request.url!.path.hasSuffix("subscribers") ? list : detail) }
        let api = api(); let student = try student()
        try await capture("classera-sms-subscribers-dark",content:ClasseraSMSView(api:api))
        try await capture("classera-sms-single-confirmation-dark",content:ClasseraSMSEditView(api:api,student:student,subscription:student.subscriptions[0],finished:{}))
        XCTAssertTrue(MockURLProtocol.requests.allSatisfy { $0.httpMethod == "GET" })
    }
    private func capture<V: View>(_ name: String,content: V) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene:scene); window.frame = CGRect(x:0,y:0,width:390,height:844)
        window.rootViewController = UIHostingController(rootView:NavigationStack { content }.preferredColorScheme(.dark).environment(\.scenePhase,.active))
        window.makeKeyAndVisible(); defer { window.isHidden = true; window.rootViewController = nil }
        let ready = expectation(description:name); DispatchQueue.main.asyncAfter(deadline:.now()+1) { ready.fulfill() }
        await fulfillment(of:[ready],timeout:4); window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds:window.bounds).image { _ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:true) }
        let attachment = XCTAttachment(image:image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
