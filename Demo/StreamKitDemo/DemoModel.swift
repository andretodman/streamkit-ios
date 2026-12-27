import PubfuseStreamKit
import SwiftUI

@MainActor
final class DemoModel: ObservableObject {
    struct Share: Identifiable { let id = UUID(); let url: URL }

    let room = PFStreamKitRoom()
    private let account = DemoAccount()

    @Published private(set) var signedIn: Bool
    @Published private(set) var busy = false
    @Published private(set) var needsProject = false
    @Published private(set) var recorded = false
    @Published private(set) var message: String?
    /// A link that was opened or pasted. The person confirms it before the app joins.
    @Published private(set) var invitation: RoomLink?
    /// The room we are in, or nil on the start page.
    @Published private(set) var joined: RoomLink?
    /// Set when we opened the room ourselves, so we can make watch links.
    @Published private(set) var mine: DemoAccount.Room?
    /// Our own picture is mirrored only when it comes from the front camera.
    @Published private(set) var frontCamera = true
    @Published var share: Share?
    private var recordingCheck: Task<Void, Never>?

    init() { signedIn = account.signedIn }

    func signIn(email: String, password: String) {
        work { try await self.account.signIn(email: email, password: password); self.signedIn = true }
    }
    func signOut() { account.signOut(); signedIn = false; needsProject = false }
    func createProject() { work { try await self.account.createProject(); self.needsProject = false } }

    func open(_ link: String) {
        if joined != nil { leave() }
        message = nil
        invitation = RoomLink(link)
        if invitation == nil { message = "That isn't a complete Stream Kit room link. Ask for a new one." }
    }
    func forgetLink() { invitation = nil }

    func goLive() {
        work {
            do {
                let opened = try await self.account.startRoom()
                try await self.join(opened.host)
                self.mine = opened
            } catch DemoAccount.Problem.noProject {
                self.needsProject = true
            }
        }
    }

    func acceptLink() {
        guard let link = invitation else { return }
        work { try await self.join(link); self.invitation = nil }
    }

    /// This is all it takes to join with the Stream Kit SDK. It asks for the camera and microphone when needed.
    private func join(_ link: RoomLink) async throws {
        do {
            try await room.join(serverUrl: link.url, token: link.token, publish: link.canPublish)
        } catch {
            room.disconnect()
            throw error
        }
        frontCamera = true
        joined = link
        UIApplication.shared.isIdleTimerDisabled = true
        recordingCheck = Task { [weak self, account] in
            while !Task.isCancelled {
                if let recorded = try? await account.isRecorded(token: link.token) { self?.recorded = recorded }
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    func leave() {
        recordingCheck?.cancel()
        room.disconnect()
        joined = nil
        mine = nil
        recorded = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func flipCamera() { room.switchCamera(); frontCamera.toggle() }

    func inviteViewer() {
        guard let mine else { return }
        work { self.share = Share(url: try await self.account.watchLink(for: mine)) }
    }

    private func work(_ block: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            do { try await block() } catch {
                message = error.localizedDescription
                signedIn = account.signedIn
            }
            busy = false
        }
    }
}
