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
        version = value("CFBundleShortVersionString")
        build = value("CFBundleVersion")
    }

    var label: String { "Version \(version) · Build \(build)" }
}
