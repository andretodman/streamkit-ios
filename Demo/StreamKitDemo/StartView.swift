import SwiftUI

struct StartView: View {
    @EnvironmentObject private var model: DemoModel
    @Environment(\.openURL) private var openURL
    @State private var email = ""
    @State private var password = ""
    @State private var pasted = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let link = model.invitation { invitation(link) } else if model.signedIn { goLive } else { signIn }
                if let message = model.message { Text(message).foregroundStyle(.red) }
                if model.invitation == nil { roomLink }
            }
            .padding(24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private func invitation(_ link: RoomLink) -> some View {
        Text(link.canPublish ? "Join with your camera?" : "Watch this room?").font(.largeTitle.bold())
        Text(link.canPublish ? "People in \(link.room.isEmpty ? "the room" : link.room) will see and hear you." : link.room).foregroundStyle(.secondary)
        action(link.canPublish ? "Join" : "Watch now") { model.acceptLink() }
        Button("Not now") { model.forgetLink() }
    }

    @ViewBuilder private var goLive: some View {
        Text("Go live now").font(.largeTitle.bold())
        Text("Your camera opens in a room of your own project. Only people with your link can watch.").foregroundStyle(.secondary)
        if model.needsProject {
            Text("You need a project first. The Free plan needs no card and stops at its limit. By creating a project you agree to the Stream Kit Terms and Privacy Policy.")
            action("Create a free project") { model.createProject() }
            HStack(spacing: 24) {
                Button("Terms") { visit("/terms") }
                Button("Privacy Policy") { visit("/privacy") }
            }
        } else {
            action("Go live") { model.goLive() }
        }
    }

    @ViewBuilder private var signIn: some View {
        Text("See yourself live in a minute").font(.largeTitle.bold())
        Text("Sign in with your Stream Kit account.").foregroundStyle(.secondary)
        TextField("Email", text: $email).textContentType(.username).keyboardType(.emailAddress).plainInput()
        SecureField("Password", text: $password).textContentType(.password).plainInput()
        action("Sign in") { model.signIn(email: email, password: password) }.disabled(email.isEmpty || password.isEmpty)
        Button("Create a free account") { visit("/signup") }
    }

    @ViewBuilder private var roomLink: some View {
        Divider().padding(.vertical, 8)
        Text("Got a room link?").font(.headline)
        TextField("Paste it here", text: $pasted).keyboardType(.URL).plainInput()
        Button("Open room") { model.open(pasted) }.buttonStyle(.bordered).disabled(pasted.isEmpty)
        if model.signedIn { Button("Sign out") { model.signOut() } }
    }

    private func visit(_ path: String) { openURL(URL(string: DemoAccount.server + path)!) }

    private func action(_ title: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Group { if model.busy { ProgressView().tint(.black) } else { Text(title).font(.title3.weight(.semibold)) } }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity, minHeight: 40)
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.busy)
    }
}

private extension View {
    func plainInput() -> some View {
        textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder).controlSize(.large)
    }
}
