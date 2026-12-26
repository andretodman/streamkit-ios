# Pubfuse Stream Kit for iOS

Live video and audio rooms for iPhone and iPad apps, on [Pubfuse Stream Kit](https://streamkit.pubfuse.com). iOS 15 or later.

## Install

In Xcode: File > Add Package Dependencies, then enter `https://github.com/andretodman/streamkit-ios` and add `PubfuseStreamKit`.

Add `NSCameraUsageDescription` and `NSMicrophoneUsageDescription` to your Info.plist if people will publish.

## Use

Your server asks Stream Kit for a token ([how](https://streamkit.pubfuse.com/docs)) and sends its `url` and `token` to the app. Never put your Stream Kit key or secret in the app.

```swift
import PubfuseStreamKit
import SwiftUI

struct RoomView: View {
    let url: String
    let token: String
    @StateObject private var room = PFStreamKitRoom()

    var body: some View {
        VStack {
            PFStreamKitVideoView(track: room.localVideoTrack, mirror: true)
            ForEach(room.remoteVideos) { PFStreamKitVideoView(track: $0.track) }
        }
        .task {
            // publish: true also turns on the camera and microphone. Viewers use publish: false.
            do { try await room.join(serverUrl: url, token: token, publish: true) }
            catch { print(error.localizedDescription) }
        }
        .onDisappear { room.disconnect() }
    }
}
```

- Controls: `setMicMuted(_:)`, `setCameraMuted(_:)`, `switchCamera()`, `stopPublishing()`, `sendData(_:topic:destinations:)`
- Watch: `state`, `participants`, `remoteVideos`, `activeSpeakers`, `connectionQuality`, `canPublish`, `lastError`, `dataReceived`
- Support: `diagnostics()` returns the connection details as JSON

If the connection drops, `state` becomes `disconnected` and `closedByUser` is false. Call `join` again to come back.

## License

MIT. Video runs on [WebRTC](https://github.com/webrtc-sdk/Specs), which has its own license.
