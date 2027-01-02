import SwiftUI

@main
struct OrbitApp: App {
    init() {
        NotificationCleanup.removeLocalRegistration()
        try? KeychainManager.deleteStudentsConnection()
    }
    var body: some Scene {
        WindowGroup {
            AppRootView()
                .task { try? KeychainManager.deleteStudentsConnection() }
        }
    }
}


