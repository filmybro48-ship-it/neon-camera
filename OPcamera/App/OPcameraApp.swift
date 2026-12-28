import SwiftUI

@main
public struct OPcameraApp: App {
    @StateObject private var appState = AppState()

    public init() {}

    public var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(appState)
                .preferredColorScheme(.dark)
        }
    }
}
