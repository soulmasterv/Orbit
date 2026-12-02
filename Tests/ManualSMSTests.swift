import XCTest
import SwiftUI
@testable import Orbit

@MainActor final class ManualSMSTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    override func setUp() async throws { suite = "ManualSMS.\(UUID())"; defaults = UserDefaults(suiteName: suite); MockURLProtocol.requests = []; MockURLProtocol.onStart = nil }
    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite); MockURLProtocol.handler = nil; MockURLProtocol.onStart = nil }
    private func api(authorize: @escaping (String) async throws -> Void = { _ in }) -> ServerAPI {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        return ServerAPI(session: URLSession(configuration: config), defaults: defaults, tokenProvider: { "fixture-owner" }, authorize: authorize, phonePilotIsForeground: { true })
    }
    private var options: Data { Data(#"{"version":1,"phone":"201000000001","production_approved":false,"classes":[{"class_name":"12F","revision":"fixture-revision","can_send":false}],"history":[]}"#.utf8) }
    func testOptionsUseExistingBearerAndKeepProductionDisabled() async throws {
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod,"GET"); XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer fixture-owner")
            XCTAssertEqual(request.url?.path,"/api/classera/sms/subscribers/201000000001/manual")
            return (200,self.options)
        }
        let result = try await api().manualSMSOptions("201000000001")
        XCTAssertFalse(result.production_approved); XCTAssertFalse(result.classes[0].can_send)
    }
    func testUncertainSendIsOnePostWithStableRequestID() async throws {
        let api = api()
        MockURLProtocol.handler = { _ in (200,try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        await api.loadDashboard(); MockURLProtocol.requests = []
        let payload = ManualSMSPayload(request_id:UUID().uuidString.lowercased(),class_name:"12F",kind:"text",text:"Fixture",expected_revision:"fixture",confirmed:true)
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod,"POST")
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String:Any])
            XCTAssertEqual(body["request_id"] as? String,payload.request_id)
            throw URLError(.timedOut)
        }
        do { _ = try await api.sendManualSMS("201000000001",payload:payload); XCTFail("Expected uncertain result") } catch {}
        XCTAssertEqual(MockURLProtocol.requests.count,1)
    }
    func testReportPayloadDoesNotContainTypedMessage() throws {
        let payload = ManualSMSPayload(request_id:UUID().uuidString.lowercased(),class_name:"12E",kind:"report",text:"",expected_revision:"fixture",confirmed:true)
        let data = try JSONEncoder().encode(payload)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(body["text"] as? String,""); XCTAssertEqual(body["kind"] as? String,"report")
    }
    func testCancelledDeviceAuthorizationNeverSubmitsSMS() async throws {
        let api = api(authorize: { _ in throw CancellationError() })
        MockURLProtocol.handler = { _ in (200,try JSONEncoder().encode(PreviewFixtures.dashboard)) }
        await api.loadDashboard(); MockURLProtocol.requests = []
        let payload = ManualSMSPayload(request_id:UUID().uuidString.lowercased(),class_name:"12F",kind:"text",text:"Fixture",expected_revision:"fixture",confirmed:true)
        do { _ = try await api.sendManualSMS("201000000001",payload:payload); XCTFail("Expected cancelled authorization") } catch {}
        XCTAssertTrue(MockURLProtocol.requests.isEmpty)
    }
    func testToolsAndManualSMSIPhoneLayoutsNeverSend() async throws {
        MockURLProtocol.handler = { request in XCTAssertEqual(request.httpMethod,"GET"); return (200,self.options) }
        let api = api()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for (name,content) in [("orbit-tools",AnyView(OrbitToolsView(api:api,requestCommand:{ _ in XCTFail("No action") }))),
                               ("sms-manual-send",AnyView(ClasseraManualSMSView(api:api,phone:"201000000001")))] {
            let window=UIWindow(windowScene:scene); window.frame=CGRect(x:0,y:0,width:390,height:844)
            window.rootViewController=UIHostingController(rootView:NavigationStack { content }.preferredColorScheme(.dark).environment(\.scenePhase,.active))
            window.makeKeyAndVisible(); defer { window.isHidden=true;window.rootViewController=nil }
            try await Task.sleep(for:.seconds(1));window.layoutIfNeeded()
            let image=UIGraphicsImageRenderer(bounds:window.bounds).image { _ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:true) }
            let attachment=XCTAttachment(image:image);attachment.name=name;attachment.lifetime = .keepAlways;add(attachment)
        }
        XCTAssertFalse(MockURLProtocol.requests.contains { $0.httpMethod == "POST" })
    }
}
