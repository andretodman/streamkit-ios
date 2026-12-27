import Foundation

/// A Stream Kit room link: https://streamkit.pubfuse.com/join#u=<signal URL>&t=<token>&r=<room>&m=<role>
struct RoomLink: Equatable {
    let url: String
    let token: String
    let room: String
    let role: String
    var canPublish: Bool { role != "viewer" }

    init?(_ text: String) {
        guard let hash = text.firstIndex(of: "#") else { return nil }
        var form = URLComponents()
        // The page writes the fields like a form, so a plus sign means a space.
        form.percentEncodedQuery = text[text.index(after: hash)...].trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "+", with: "%20")
        func field(_ name: String) -> String? { form.queryItems?.first { $0.name == name }?.value }
        guard let url = field("u"), let token = field("t"), !token.isEmpty,
              // Anyone can make a link, so never send this phone's camera anywhere but to Stream Kit.
              let parts = URLComponents(string: url), parts.scheme == "wss", parts.host?.hasSuffix(".pubfuse.com") == true else { return nil }
        self.url = url
        self.token = token
        room = field("r") ?? ""
        role = field("m") ?? "viewer"
    }
}
