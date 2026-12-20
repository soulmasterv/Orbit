import XCTest
@testable import Orbit

final class ClasseraExamBreakTests: XCTestCase {
    private func state(globalPaused: Bool, classFPaused: Bool, classEPaused: Bool) throws -> ClasseraExamBreakState {
        let payload = """
        {
          "global_paused": \(globalPaused),
          "classes": {
            "12F": {"effective_paused": \(classFPaused), "eligible_from": null},
            "12E": {"effective_paused": \(classEPaused), "eligible_from": null}
          }
        }
        """
        return try JSONDecoder().decode(ClasseraExamBreakState.self, from: Data(payload.utf8))
    }

    func testResumeAllIsUnavailableWhenOnlyAClassIsPaused() throws {
        let value = try state(globalPaused: false, classFPaused: true, classEPaused: false)
        XCTAssertFalse(value.canResumeAll)
    }

    func testResumeAllIsAvailableWhenGlobalPauseIsEnabled() throws {
        let value = try state(globalPaused: true, classFPaused: true, classEPaused: true)
        XCTAssertTrue(value.canResumeAll)
    }

    func testResumeAllIsUnavailableWhenNothingIsPaused() throws {
        let value = try state(globalPaused: false, classFPaused: false, classEPaused: false)
        XCTAssertFalse(value.canResumeAll)
    }
}
