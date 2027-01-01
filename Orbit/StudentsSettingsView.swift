import SwiftUI

// Kept as a compatibility route for older in-app navigation. The obsolete
// School Bot / AI connection is no longer configurable from Orbit.
struct StudentsSettingsView: View {
    @ObservedObject var api: ServerAPI
    var body: some View { ConnectionsView(api: api) }
}
