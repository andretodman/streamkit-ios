import SwiftUI

@main
struct StreamKitDemoApp: App {
    @StateObject private var model = DemoModel()

    var body: some Scene {
        WindowGroup {
            Group {
                if model.joined != nil { RoomView(room: model.room) } else { StartView() }
            }
            .environmentObject(model)
            .preferredColorScheme(.dark)
            .onOpenURL { model.open($0.absoluteString) }
        }
    }
}
