import PubfuseStreamKit
import SwiftUI

struct RoomView: View {
    @EnvironmentObject private var model: DemoModel
    @ObservedObject var room: PFStreamKitRoom

    private var publishing: Bool { model.joined?.canPublish == true }
    private var connected: Bool { room.state == "connected" }
    private var others: Int { room.participants.count } // everyone but us

    var body: some View {
        VStack(spacing: 8) {
            status.padding(.horizontal)
            VStack(spacing: 4) {
                if let mine = room.localVideoTrack { PFStreamKitVideoView(track: mine, mirror: model.frontCamera, fill: false).accessibilityLabel("Your camera") }
                ForEach(room.remoteVideos) { PFStreamKitVideoView(track: $0.track, fill: false).accessibilityLabel("Video from \($0.identity)") }
                if room.localVideoTrack == nil && room.remoteVideos.isEmpty { Text("Nobody is sharing video yet.").foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            controls.padding()
        }
        .sheet(item: $model.share) { ShareSheet(url: $0.url) }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if connected {
                    Text(publishing ? "LIVE" : "WATCHING").font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4).background(Color(red: 0.85, green: 0.18, blue: 0.23), in: Capsule())
                }
                Text(!connected ? "Disconnected" : others == 1 ? "1 other person here" : "\(others) others here").foregroundStyle(.secondary)
            }
            if model.recorded { Text("This room is being recorded.").foregroundStyle(.red) }
            if let problem = model.message ?? room.lastError { Text(problem).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if publishing && connected {
                HStack {
                    Button(room.micMuted ? "Unmute" : "Mute") { room.setMicMuted(!room.micMuted) }
                    Button(room.cameraMuted ? "Camera on" : "Camera off") { room.setCameraMuted(!room.cameraMuted) }
                    Button("Flip") { model.flipCamera() }
                }
            }
            HStack {
                if model.mine != nil {
                    Button { model.inviteViewer() } label: { Text("Invite a viewer").foregroundStyle(.black) }.buttonStyle(.borderedProminent).disabled(model.busy)
                }
                Button("Leave", role: .destructive) { model.leave() }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
