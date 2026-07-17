import SwiftUI

@main
struct AfterwardApp: App {
    @StateObject private var model = CaptureModel()

    var body: some Scene {
        MenuBarExtra {
            CaptureView(model: model)
                .frame(width: 390)
        } label: {
            Image(systemName: model.isBuffering ? "record.circle.fill" : "viewfinder")
        }
        .menuBarExtraStyle(.window)
    }
}
